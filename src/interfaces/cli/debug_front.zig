//! The debugger's front end: `--debug-script FILE`, `--debug` and
//! `--gdb PORT`.
//!
//! ```
//! ra8_emulator firmware.elf [--cpu1 IMAGE.elf] --debug-script session.gdb
//! ra8_emulator firmware.elf [--cpu1 IMAGE.elf] --debug
//! ra8_emulator firmware.elf [--cpu1 IMAGE.elf] --gdb 3333
//! ```
//!
//! `--gdb` listens on 127.0.0.1 for one gdb connection and serves the same
//! session over the remote protocol, each core a thread, until gdb detaches.
//!
//! The first plays a script and prints its transcript, each command echoed
//! behind the prompt. The second reads commands from the terminal until
//! `quit` or end of input. Both load the image onto the board, reset out of
//! its vector table, and hand the core to a debugger session; `run` starts
//! from the reset handler, under the run loop with the same time base,
//! NVIC, board tick and reset handling an ordinary run has. With `--cpu1`, the second core comes up on the
//! same board from its own image, the way an ordinary run brings it up,
//! and `core 1` selects it. Either flag takes over the whole invocation, so
//! neither mixes with the run-and-report flags.

const std = @import("std");

const cli_diag = @import("cli_diag.zig");
const cpu_choice = @import("ra8_chip").core.cpu.choice;
const machine_mod = @import("ra8_chip").core.machine;
const script = @import("ra8_session").script;
const session_mod = @import("ra8_session").session;
const zig_debug_front = @import("zig/debug_front.zig");

pub const usage =
    \\usage: ra8_emulator [options] <firmware.elf> --debug-script FILE
    \\       ra8_emulator [options] <firmware.elf> --debug
    \\       ra8_emulator [options] <firmware.elf> --gdb PORT [--persist]
    \\  options: [--part NAME] [--cpu1 IMAGE.elf] [--cpu zig]
    \\           [--board-profile FILE] [--sd-image PATH [--sd-writable]]
    \\           [--history DIR|off]
    \\
;

pub const limits = struct {
    /// The largest image or script read in. Firmware images here run to a
    /// few megabytes with their debug sections.
    pub const max_file: usize = 64 * 1024 * 1024;
    /// The longest command line read from the terminal.
    pub const max_line: usize = 1024;
};

pub const flags = struct {
    pub const script = "--debug-script";
    pub const interactive = "--debug";
    pub const gdb = "--gdb";
    pub const persist = "--persist";
    pub const cpu1 = "--cpu1";
    pub const cpu = "--cpu";
    pub const part = "--part";
    pub const device = "--device";
    pub const board_profile = "--board-profile";
    pub const sd_image = "--sd-image";
    pub const sd_writable = "--sd-writable";
    pub const history = "--history";
};

pub const Mode = union(enum) {
    script: []const u8,
    interactive,
    /// The local TCP port gdb connects to.
    gdb: u16,
};

/// What the debugger command line asked for.
pub const Request = struct {
    mode: Mode,
    /// The image the second core runs, when one was named.
    cpu1: ?[]const u8 = null,
    /// The image CPU0 runs.
    image: []const u8 = "",
    /// Which CPU the session drives (`--cpu`, anywhere on the line).
    cpu: cpu_choice.Choice = .zig,
    /// Which machine the session models (`--part`, anywhere on the line).
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8d2,
    /// Keep listening for subsequent GDB connections after detach/close (`--persist`).
    persist: bool = false,
    /// Optional board profile file path (`--board-profile`).
    board_profile: ?[]const u8 = null,
    /// Optional sparse SDHI raw image path (`--sd-image`) and writeback (`--sd-writable`).
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    /// Optional history spec (`--history DIR|off`).
    history: ?[]const u8 = null,
};

/// The debugger request the command line makes, or null when it asks for
/// an ordinary run. A malformed debugger command line is reported as such
/// rather than handed to the ordinary parser. Flags and image may appear in any order.
pub fn wanted(argv: []const []const u8) ?error{BadUsage}!Request {
    return wantedWithCatalog(argv, &machine_mod.catalog.all);
}

fn wantedWithCatalog(
    argv: []const []const u8,
    machines: []const *const machine_mod.Machine,
) ?error{BadUsage}!Request {
    if (!hasDebugFlag(argv)) return null;
    var req: Request = .{ .mode = .interactive };
    var mode_set = false;
    var image_set = false;
    var index: usize = if (argv.len > 0) 1 else 0;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (try parseModeFlag(&req, &mode_set, argv, &index)) continue;
        if (try parseOptionFlag(&req, machines, argv, &index)) continue;
        if (arg.len == 0 or arg[0] == '-' or image_set) return error.BadUsage;
        req.image = arg;
        image_set = true;
    }
    try validateRequest(req, mode_set, image_set);
    return req;
}

fn validateRequest(req: Request, mode_set: bool, image_set: bool) error{BadUsage}!void {
    if (!mode_set or !image_set) return error.BadUsage;
    if (req.cpu1 != null and !req.machine.hasSecond()) return error.BadUsage;
    if (req.sd_writable and req.sd_image == null) return error.BadUsage;
    if (req.persist and req.mode != .gdb) return error.BadUsage;
}

fn hasDebugFlag(argv: []const []const u8) bool {
    if (argv.len <= 1) return false;
    for (argv[1..]) |arg| if (isDebugFlag(arg)) return true;
    return false;
}

fn nextArg(argv: []const []const u8, index: *usize) error{BadUsage}![]const u8 {
    index.* += 1;
    if (index.* >= argv.len) return error.BadUsage;
    return argv[index.*];
}

fn parseModeFlag(req: *Request, mode_set: *bool, argv: []const []const u8, index: *usize) error{BadUsage}!bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, flags.interactive)) {
        if (mode_set.*) return error.BadUsage;
        req.mode = .interactive;
        mode_set.* = true;
        return true;
    }
    if (std.mem.eql(u8, arg, flags.gdb)) {
        if (mode_set.*) return error.BadUsage;
        const raw = try nextArg(argv, index);
        const port = std.fmt.parseInt(u16, raw, 10) catch return error.BadUsage;
        req.mode = .{ .gdb = port };
        mode_set.* = true;
        return true;
    }
    if (std.mem.eql(u8, arg, flags.script)) {
        if (mode_set.*) return error.BadUsage;
        req.mode = .{ .script = try nextArg(argv, index) };
        mode_set.* = true;
        return true;
    }
    return false;
}

fn parseOptionFlag(
    req: *Request,
    machines: []const *const machine_mod.Machine,
    argv: []const []const u8,
    index: *usize,
) error{BadUsage}!bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, flags.cpu)) {
        req.cpu = cpu_choice.Choice.parse(try nextArg(argv, index)) orelse return error.BadUsage;
    } else if (isPartFlag(arg)) {
        req.machine = machine_mod.catalog.findIn(machines, try nextArg(argv, index)) orelse return error.BadUsage;
    } else if (std.mem.eql(u8, arg, flags.cpu1)) {
        if (req.cpu1 != null) return error.BadUsage;
        req.cpu1 = try nextArg(argv, index);
    } else if (std.mem.eql(u8, arg, flags.persist)) {
        req.persist = true;
    } else if (std.mem.eql(u8, arg, flags.board_profile)) {
        req.board_profile = try nextArg(argv, index);
    } else if (std.mem.eql(u8, arg, flags.sd_image)) {
        req.sd_image = try nextArg(argv, index);
    } else if (std.mem.eql(u8, arg, flags.sd_writable)) {
        req.sd_writable = true;
    } else if (std.mem.eql(u8, arg, flags.history)) {
        req.history = try nextArg(argv, index);
    } else return false;
    return true;
}

fn isPartFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, flags.part) or std.mem.eql(u8, arg, flags.device);
}

fn isDebugFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, flags.script) or
        std.mem.eql(u8, arg, flags.interactive) or
        std.mem.eql(u8, arg, flags.gdb);
}

/// A command line the run parser refused. The debugger flags are not run
/// flags, so a debugger invocation lands here: run it, print the
/// debugger's usage when it is malformed, or the run usage when it was
/// never a debugger invocation at all.
pub fn refused(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    return refusedWithError(allocator, io, argv, error.UnknownFlag, .{});
}

pub fn refusedWithError(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    err: anyerror,
    diag: cli_diag.Diag,
) !u8 {
    const asked = wanted(argv) orelse {
        cli_diag.printParseError(err, diag);
        return 2;
    };
    const request = asked catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    return run(allocator, io, argv, request);
}

/// Hand the image path to the public harness-backed Zig debugger.
pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, request: Request) !u8 {
    _ = argv;
    // Unbuffered, so the prompt shows before the read that follows it.
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    return zig_debug_front.run(allocator, io, request, &stdout.interface);
}

/// Prompt, read a line, apply it, until `quit` or the end of input.
pub fn converse(io: std.Io, target: anytype, out: anytype) !void {
    var buffer: [limits.max_line]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buffer);
    return converseFrom(&stdin.interface, target, out);
}

/// Reader-injected interactive loop supporting Windows CRLF and overlong-line EOF.
pub fn converseFrom(input: *std.Io.Reader, target: anytype, out: anytype) !void {
    while (true) {
        try out.print("{s}", .{script.prompt});
        const raw = readNextLine(input, out) catch |err| switch (err) {
            error.LineTooLongContinue => continue,
            error.LineTooLongEof => return,
            else => return err,
        } orelse return out.print("\n", .{});
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (try script.one(target, line, out, false) == .quit) return;
    }
}

fn readNextLine(input: *std.Io.Reader, out: anytype) !?[]u8 {
    return input.takeDelimiter('\n') catch |err| {
        if (err != error.StreamTooLong) return err;
        const eof = try discardToNewline(input);
        try out.print("error: LineTooLong\n", .{});
        return if (eof) error.LineTooLongEof else error.LineTooLongContinue;
    };
}

fn discardToNewline(input: *std.Io.Reader) !bool {
    _ = input.discardDelimiterInclusive('\n') catch |err| {
        if (err == error.EndOfStream) return true;
        return err;
    };
    return false;
}

test "an ordinary run is left to the ordinary parser" {
    try std.testing.expectEqual(null, wanted(&.{ "ra8_emulator", "fw.elf", "--ms", "2" }));
}

test "a script and the terminal are both asked for after the image" {
    const scripted = try wanted(&.{ "ra8_emulator", "fw.elf", "--debug-script", "s.gdb" }).?;
    try std.testing.expectEqualStrings("s.gdb", scripted.mode.script);
    try std.testing.expectEqual(null, scripted.cpu1);
    const typed = try wanted(&.{ "ra8_emulator", "fw.elf", "--debug" }).?;
    try std.testing.expectEqual(Mode.interactive, typed.mode);
}

test "the second core's image comes before the debugger flag" {
    const both = try wanted(&.{ "ra8_emulator", "fw.elf", "--cpu1", "cpu1.elf", "--debug-script", "s.gdb" }).?;
    try std.testing.expectEqualStrings("cpu1.elf", both.cpu1.?);
    try std.testing.expectEqualStrings("s.gdb", both.mode.script);
    const typed = try wanted(&.{ "ra8_emulator", "fw.elf", "--cpu1", "cpu1.elf", "--debug" }).?;
    try std.testing.expectEqualStrings("cpu1.elf", typed.cpu1.?);
}

test "a debugger flag mixed with run flags, or missing its file, is bad usage" {
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--debug-script" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--debug", "--ms", "2" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--ms", "2", "--debug" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--cpu1", "--debug" }).?);
    const before = try wanted(&.{ "ra8_emulator", "--debug", "fw.elf" }).?;
    try std.testing.expectEqualStrings("fw.elf", before.image);
    const after = try wanted(&.{ "ra8_emulator", "fw.elf", "--debug", "--cpu1", "c.elf" }).?;
    try std.testing.expectEqualStrings("c.elf", after.cpu1.?);
}

test "--gdb takes a port, after the second core's image when there is one" {
    const served = try wanted(&.{ "ra8_emulator", "fw.elf", "--gdb", "3333" }).?;
    try std.testing.expectEqual(@as(u16, 3333), served.mode.gdb);
    const both = try wanted(&.{ "ra8_emulator", "fw.elf", "--cpu1", "cpu1.elf", "--gdb", "1234" }).?;
    try std.testing.expectEqualStrings("cpu1.elf", both.cpu1.?);
    try std.testing.expectEqual(@as(u16, 1234), both.mode.gdb);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--gdb" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--gdb", "port" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--gdb", "70000" }).?);
}

test "the debugger picks a machine from the catalog it is handed" {
    const single: machine_mod.Machine = .{
        .name = "single-m33",
        .label = "SINGLE-M33",
        .cores = .{ .primary = machine_mod.core.cortexM33(.{ .security = false, .fpu = .single, .systicks = 1 }) },
        .part = .ra8d2,
    };
    const list = [_]*const machine_mod.Machine{ &machine_mod.catalog.ra8d2, &single };
    const picked = try wantedWithCatalog(
        &.{ "ra8_emulator", "fw.elf", "--debug", "--part", "single-m33" },
        &list,
    ).?;
    try std.testing.expectEqual(&single, picked.machine);
    try std.testing.expectEqual(Mode.interactive, picked.mode);
    const defaulted = try wantedWithCatalog(&.{ "ra8_emulator", "fw.elf", "--gdb", "3333" }, &list).?;
    try std.testing.expectEqual(&machine_mod.catalog.ra8d2, defaulted.machine);
    const dual = try wantedWithCatalog(
        &.{ "ra8_emulator", "--device", "ra8d2", "fw.elf", "--cpu1", "c.elf", "--debug" },
        &list,
    ).?;
    try std.testing.expectEqualStrings("c.elf", dual.cpu1.?);
    const unknown = wantedWithCatalog(&.{ "ra8_emulator", "fw.elf", "--debug", "--part", "ra8p1" }, &list);
    try std.testing.expectError(error.BadUsage, unknown.?);
    const trailing = wantedWithCatalog(&.{ "ra8_emulator", "fw.elf", "--debug", "--part" }, &list);
    try std.testing.expectError(error.BadUsage, trailing.?);
    const absent = wantedWithCatalog(
        &.{ "ra8_emulator", "fw.elf", "--cpu1", "c.elf", "--debug", "--part", "single-m33" },
        &list,
    );
    try std.testing.expectError(error.BadUsage, absent.?);
}

test "a program named like a flag is not taken as one" {
    const request = try wanted(&.{ "--part", "fw.elf", "--debug" }).?;
    try std.testing.expectEqualStrings("fw.elf", request.image);
}

test "converseFrom handles Windows CRLF lines and overlong lines terminated at EOF" {
    const Dummy = struct {
        pub fn apply(_: *@This(), command: anytype, _: anytype) !session_mod.Outcome {
            return if (command == .quit) .quit else .more;
        }
    };
    const ChunkReader = struct {
        data: []const u8,
        pos: usize = 0,
        reader: std.Io.Reader,

        fn init(data: []const u8, buf: []u8) @This() {
            return .{
                .data = data,
                .reader = .{
                    .vtable = &.{ .stream = stream },
                    .buffer = buf,
                    .seek = 0,
                    .end = 0,
                },
            };
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            if (self.pos >= self.data.len) return error.EndOfStream;
            const take = limit.minInt(self.data.len - self.pos);
            const n = try w.write(self.data[self.pos..][0..take]);
            self.pos += n;
            return n;
        }
    };

    var dummy: Dummy = .{};
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var crlf_reader = std.Io.Reader.fixed("quit\r\n");
    try converseFrom(&crlf_reader, &dummy, &out.writer);
    try std.testing.expectEqualStrings(script.prompt, out.written());

    out.clearRetainingCapacity();
    var scratch: [16]u8 = undefined;
    var chunk = ChunkReader.init("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", &scratch);
    try converseFrom(&chunk.reader, &dummy, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "error: LineTooLong\n") != null);
}

test "gdb accepts flexible flag order, --persist, --board-profile, --sd-image, and --history (RA8EMU-1711)" {
    const req = try wanted(&.{
        "ra8_emulator",
        "--gdb",
        "3333",
        "--persist",
        "--board-profile",
        "ek.toml",
        "--sd-image",
        "sd.img",
        "--sd-writable",
        "--history",
        "off",
        "fw.elf",
        "--cpu1",
        "c1.elf",
    }).?;
    try std.testing.expectEqual(@as(u16, 3333), req.mode.gdb);
    try std.testing.expect(req.persist);
    try std.testing.expectEqualStrings("fw.elf", req.image);
    try std.testing.expectEqualStrings("c1.elf", req.cpu1.?);
    try std.testing.expectEqualStrings("ek.toml", req.board_profile.?);
    try std.testing.expectEqualStrings("sd.img", req.sd_image.?);
    try std.testing.expect(req.sd_writable);
    try std.testing.expectEqualStrings("off", req.history.?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--debug", "--persist" }).?);
}
