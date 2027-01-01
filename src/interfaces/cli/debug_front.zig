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

const cli = @import("cli.zig");
const cpu_choice = @import("ra8_chip").core.cpu.choice;
const machine_mod = @import("ra8_chip").core.machine;
const script = @import("ra8_session").script;
const session_mod = @import("ra8_session").session;
const zig_debug_front = @import("zig/debug_front.zig");

pub const usage =
    \\usage: ra8_emulator <firmware.elf> [--cpu1 IMAGE.elf] --debug-script FILE
    \\       ra8_emulator <firmware.elf> [--cpu1 IMAGE.elf] --debug
    \\       ra8_emulator <firmware.elf> [--cpu1 IMAGE.elf] --gdb PORT
    \\       --cpu zig may go anywhere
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
    pub const cpu1 = "--cpu1";
    pub const cpu = "--cpu";
    pub const part = "--part";
    pub const device = "--device";
    pub const esp32c6 = "--esp32c6";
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
    /// Optional ESP32-C6 RV32IMC image for multi-arch GDB debugging (`--esp32c6`).
    esp32c6: ?[]const u8 = null,
};

/// The most arguments a debugger command line carries.
const max_args = 16;

/// The debugger request the command line makes, or null when it asks for
/// an ordinary run. A malformed debugger command line is reported as such
/// rather than handed to the ordinary parser.
pub fn wanted(argv: []const []const u8) ?error{BadUsage}!Request {
    return wantedWithCatalog(argv, &machine_mod.catalog.all);
}

fn wantedWithCatalog(
    argv: []const []const u8,
    machines: []const *const machine_mod.Machine,
) ?error{BadUsage}!Request {
    if (!hasDebugFlag(argv)) return null;
    var rest_buffer: [max_args][]const u8 = undefined;
    const globals = stripGlobals(argv, machines, &rest_buffer) catch |err| return err;
    var request = (plain(globals.rest) orelse return null) catch |err| return err;
    request.cpu = globals.cpu;
    request.machine = globals.machine;
    request.esp32c6 = globals.esp32c6;
    if (request.cpu1 != null and !request.machine.hasSecond()) return error.BadUsage;
    return request;
}

const Globals = struct {
    rest: []const []const u8,
    cpu: cpu_choice.Choice,
    machine: *const machine_mod.Machine,
    esp32c6: ?[]const u8,
};

fn hasDebugFlag(argv: []const []const u8) bool {
    for (argv) |arg| if (isDebugFlag(arg)) return true;
    return false;
}

fn stripGlobals(
    argv: []const []const u8,
    machines: []const *const machine_mod.Machine,
    buf: *[max_args][]const u8,
) error{BadUsage}!Globals {
    var rest: std.ArrayList([]const u8) = .initBuffer(buf);
    var state: GlobalState = .{ .machine = &machine_mod.catalog.ra8d2 };
    const program = argv[0..@min(1, argv.len)];
    rest.appendSliceAssumeCapacity(program);
    var index: usize = program.len;
    while (index < argv.len) : (index += 1) {
        if (try takeGlobalFlag(argv, &index, machines, &state)) continue;
        rest.appendBounded(argv[index]) catch return error.BadUsage;
    }
    return .{ .rest = rest.items, .cpu = state.cpu, .machine = state.machine, .esp32c6 = state.esp32c6 };
}

const GlobalState = struct {
    cpu: cpu_choice.Choice = .zig,
    machine: *const machine_mod.Machine,
    esp32c6: ?[]const u8 = null,
};

fn takeGlobalFlag(
    argv: []const []const u8,
    index: *usize,
    machines: []const *const machine_mod.Machine,
    state: *GlobalState,
) error{BadUsage}!bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, flags.cpu)) {
        index.* += 1;
        if (index.* >= argv.len) return error.BadUsage;
        state.cpu = cpu_choice.Choice.parse(argv[index.*]) orelse return error.BadUsage;
        return true;
    }
    if (isPartFlag(arg)) {
        index.* += 1;
        if (index.* >= argv.len) return error.BadUsage;
        state.machine = machine_mod.catalog.findIn(machines, argv[index.*]) orelse return error.BadUsage;
        return true;
    }
    if (std.mem.eql(u8, arg, flags.esp32c6)) {
        index.* += 1;
        if (index.* >= argv.len) return error.BadUsage;
        state.esp32c6 = argv[index.*];
        return true;
    }
    return false;
}

fn isPartFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, flags.part) or std.mem.eql(u8, arg, flags.device);
}

/// `wanted` with `--cpu` taken out.
fn plain(argv: []const []const u8) ?error{BadUsage}!Request {
    const at = for (argv, 0..) |arg, index| {
        if (isDebugFlag(arg)) break index;
    } else return null;
    var request = Request{ .mode = .interactive };
    var index: usize = 2;
    if (index + 1 < argv.len and std.mem.eql(u8, argv[index], flags.cpu1)) {
        request.cpu1 = argv[index + 1];
        index += 2;
    }
    if (index != at) return error.BadUsage;
    request.image = argv[1];
    if (std.mem.eql(u8, argv[at], flags.interactive)) {
        return if (argv.len == at + 1) request else error.BadUsage;
    }
    if (argv.len != at + 2) return error.BadUsage;
    if (std.mem.eql(u8, argv[at], flags.gdb)) {
        const port = std.fmt.parseInt(u16, argv[at + 1], 10) catch return error.BadUsage;
        request.mode = .{ .gdb = port };
        return request;
    }
    request.mode = .{ .script = argv[at + 1] };
    return request;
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
    const asked = wanted(argv) orelse {
        std.debug.print("{s}", .{cli.usage});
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
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "--debug", "fw.elf" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--cpu1", "--debug" }).?);
    try std.testing.expectError(error.BadUsage, wanted(&.{ "ra8_emulator", "fw.elf", "--debug", "--cpu1", "c.elf" }).?);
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
