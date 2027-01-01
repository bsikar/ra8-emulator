//! Probe invocations (`ra8_probe` default, legacy SEGGER J-Link Commander
//! fallback): list attached probes, read one probe's core and optional factory
//! part-number identity, and run verified core debug, flash/verify, and reset
//! actions. Every call names the probe by USB serial, never by list position,
//! and runs within a bounded deadline with cancellation.
const builtin = @import("builtin");
const std = @import("std");

const elf_image = @import("elf_image.zig");
const emu_list = @import("emu_list.zig");
const identity = @import("identity.zig");
const ra8_probe = @import("ra8_probe.zig");
const run_tool = @import("run.zig");
const targets = @import("../targets.zig");

pub const Backend = ra8_probe.Backend;

pub fn defaultProgram() []const u8 {
    return ra8_probe.default_program;
}

pub const Tool = struct {
    /// Probe binary: `ra8_probe` (`ra8_probe.exe` on Windows) by default, or
    /// legacy SEGGER J-Link Commander (`JLink.exe` / `JLinkExe`).
    program: []const u8 = ra8_probe.default_program,
    /// Existing directory for the per-call command and staging files.
    scratch: []const u8,
    timeout_ms: u32 = 15_000,
    cancel: ?*const std.atomic.Value(bool) = null,
    backend: Backend = .auto,

    pub fn isRa8Probe(self: Tool) bool {
        return ra8_probe.resolveBackend(self.backend, self.program) == .ra8_probe;
    }

    pub fn execConfig(self: Tool) ra8_probe.ExecConfig {
        return .{
            .program = self.program,
            .scratch = self.scratch,
            .timeout_ms = self.timeout_ms,
            .cancel = self.cancel,
        };
    }
};

pub const PartSpec = struct {
    addr: u32 = 0,
    expected: []const u8 = "",
};

pub const Outcome = struct {
    identity: identity.Identity,
    registers: ?identity.Registers = null,
};

pub const FlashOutcome = struct {
    identity: identity.Identity,
    sha256: [64]u8,
    segments: usize,
    bytes: usize,
};

pub fn list(io: std.Io, tool: Tool, out: []emu_list.Probe, text: []u8) ![]emu_list.Probe {
    if (tool.isRa8Probe()) return ra8_probe.list(io, tool.execConfig(), out, text);
    const result = try script(io, tool, "list", "ShowEmuList USB\nexit\n", &.{}, text);
    if (result.code != 0) return error.ProbeToolFailed;
    return emu_list.parse(result.output, out);
}

/// Connects over SWD to the probe with `serial` and reads CPUID without
/// halting or writing anything.
pub fn identify(io: std.Io, tool: Tool, serial: u64, device: []const u8, text: []u8) !identity.Identity {
    return identifyPart(io, tool, serial, device, null, text);
}

/// Connects over SWD to `serial` and reads CPUID plus optional 4-word factory
/// part-number registers at `part_addr` without halting or writing flash.
pub fn identifyPart(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    part_addr: ?u32,
    text: []u8,
) !identity.Identity {
    if (tool.isRa8Probe()) return ra8_probe.identifyPart(io, tool.execConfig(), serial, part_addr, text);
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    var cmd_buf: [96]u8 = undefined;
    const commands = if (part_addr) |addr|
        try std.fmt.bufPrint(&cmd_buf, "mem32 0xE000ED00 1\nmem32 0x{X:0>8} 4\nexit\n", .{addr})
    else
        "mem32 0xE000ED00 1\nexit\n";
    const extra = [_][]const u8{ "-USB", usb, "-Device", device, "-If", "SWD", "-Speed", "1000", "-AutoConnect", "1" };
    const result = try script(io, tool, usb, commands, &extra, text);
    if (result.code != 0) return error.ProbeToolFailed;
    return identity.parseWithPart(result.output, part_addr);
}

pub fn operate(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    cpuid: u32,
    action: targets.Action,
    text: []u8,
) !Outcome {
    return operateProfile(io, tool, serial, device, cpuid, .{}, action, text);
}

/// Verifies `serial`, `cpuid`, and optional factory `part` first, then executes
/// `action` on that probe.
pub fn operateProfile(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    cpuid: u32,
    part: PartSpec,
    action: targets.Action,
    text: []u8,
) !Outcome {
    const commands = switch (action) {
        .registers, .halt => "h\nregs\nexit\n",
        .step => "h\ns\nregs\nexit\n",
        .@"resume" => "g\nexit\n",
        .reset => "r\ng\nexit\n",
        .flash, .uart => return error.Unsupported,
    };
    const part_addr: ?u32 = if (part.addr != 0) part.addr else null;
    const found = try identifyPart(io, tool, serial, device, part_addr, text);
    try identity.checkWithPart(found, serial, cpuid, part.expected);
    if (tool.isRa8Probe()) {
        return .{
            .identity = found,
            .registers = try ra8_probe.operate(io, tool.execConfig(), serial, device, action, text),
        };
    }
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    const extra = [_][]const u8{ "-USB", usb, "-Device", device, "-If", "SWD", "-Speed", "1000", "-AutoConnect", "1" };
    const result = try script(io, tool, usb, commands, &extra, text);
    if (result.code != 0) return error.ProbeToolFailed;
    if ((try parseSerial(result.output)) != serial) return error.WrongProbe;
    const need_regs = action == .registers or action == .halt or action == .step;
    return .{
        .identity = found,
        .registers = if (need_regs) try identity.parseRegisters(result.output) else null,
    };
}

/// Runs an explicit J-Link Commander `commands` script against `serial` and
/// `device`, using `tool`'s scratch dir, deadline, and macOS retry logic.
pub fn runCommands(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    commands: []const u8,
    text: []u8,
) !run_tool.Result {
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    const extra = [_][]const u8{
        "-USB",
        usb,
        "-Device",
        device,
        "-If",
        "SWD",
        "-Speed",
        "1000",
        "-AutoConnect",
        "1",
    };
    return script(io, tool, usb, commands, &extra, text);
}

/// Allocates a fresh random staging token for scratch artifacts.
pub fn uniqueStageId(io: std.Io) u64 {
    return randomId(io);
}

pub fn flashAndVerify(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    cpuid: u32,
    flash_base: u32,
    flash_size: u32,
    elf: []const u8,
    text: []u8,
) !FlashOutcome {
    return flashAndVerifyProfile(io, tool, serial, device, cpuid, .{}, flash_base, flash_size, elf, text);
}

/// Validates `elf` against `flash_base..flash_base+flash_size`, verifies
/// `serial`, `cpuid`, and optional factory `part` over SWD, programs via
/// `loadfile`, and verifies every loadable segment byte-for-byte via `verifybin`.
pub fn flashAndVerifyProfile(
    io: std.Io,
    tool: Tool,
    serial: u64,
    device: []const u8,
    cpuid: u32,
    part: PartSpec,
    flash_base: u32,
    flash_size: u32,
    elf: []const u8,
    text: []u8,
) !FlashOutcome {
    var seg_buf: [elf_image.max_segments]elf_image.Segment = undefined;
    const summary = try elf_image.parse(elf, &seg_buf);
    try elf_image.checkWindow(summary.segments, flash_base, flash_size);
    const part_addr: ?u32 = if (part.addr != 0) part.addr else null;
    const found = try identifyPart(io, tool, serial, device, part_addr, text);
    try identity.checkWithPart(found, serial, cpuid, part.expected);

    if (tool.isRa8Probe()) {
        try ra8_probe.flashAndVerify(io, tool.execConfig(), serial, device, elf, text);
        return .{
            .identity = found,
            .sha256 = elf_image.sha256Hex(elf),
            .segments = summary.segments.len,
            .bytes = summary.total_bytes,
        };
    }

    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    const id = randomId(io);
    var dir = try std.Io.Dir.cwd().openDir(io, tool.scratch, .{});
    defer dir.close(io);
    defer cleanFlashStage(io, dir, usb, id, summary.segments.len);

    var cmd_buf: [8192]u8 = undefined;
    const commands = try stageFlashCommands(io, dir, tool.scratch, usb, id, elf, summary.segments, &cmd_buf);
    var flash_tool = tool;
    flash_tool.timeout_ms = @max(tool.timeout_ms, 45_000);
    const extra = [_][]const u8{ "-USB", usb, "-Device", device, "-If", "SWD", "-Speed", "1000", "-AutoConnect", "1" };
    const result = try script(io, flash_tool, usb, commands, &extra, text);
    if (result.code != 0 or hasFlashFailure(result.output)) return error.FlashFailed;
    if ((try parseSerial(result.output)) != serial) return error.WrongProbe;
    if (std.mem.count(u8, result.output, "Verify successful.") != summary.segments.len) return error.VerifyFailed;
    return .{
        .identity = found,
        .sha256 = elf_image.sha256Hex(elf),
        .segments = summary.segments.len,
        .bytes = summary.total_bytes,
    };
}

fn stageFlashCommands(
    io: std.Io,
    dir: std.Io.Dir,
    scratch: []const u8,
    usb: []const u8,
    id: u64,
    elf: []const u8,
    segments: []const elf_image.Segment,
    out: []u8,
) ![]const u8 {
    var elf_name_buf: [96]u8 = undefined;
    const elf_name = try std.fmt.bufPrint(&elf_name_buf, "flash-{s}-{x}.elf", .{ usb, id });
    try writeExclusive(io, dir, elf_name, elf);

    var writer: std.Io.Writer = .fixed(out);
    try writer.print("h\nloadfile \"{s}{c}{s}\"\n", .{ scratch, std.fs.path.sep, elf_name });
    for (segments, 0..) |seg, index| {
        var seg_name_buf: [96]u8 = undefined;
        const seg_name = try std.fmt.bufPrint(&seg_name_buf, "flash-{s}-{x}-s{d}.bin", .{ usb, id, index });
        try writeExclusive(io, dir, seg_name, seg.bytes);
        try writer.print("verifybin \"{s}{c}{s}\", 0x{X:0>8}\n", .{ scratch, std.fs.path.sep, seg_name, seg.paddr });
    }
    try writer.writeAll("exit\n");
    return writer.buffered();
}

fn cleanFlashStage(io: std.Io, dir: std.Io.Dir, usb: []const u8, id: u64, seg_count: usize) void {
    var name_buf: [128]u8 = undefined;
    const elf_name = std.fmt.bufPrint(&name_buf, "flash-{s}-{x}.elf", .{ usb, id }) catch return;
    deleteQuiet(io, dir, elf_name);
    for (0..seg_count) |index| {
        const seg_name = std.fmt.bufPrint(&name_buf, "flash-{s}-{x}-s{d}.bin", .{ usb, id, index }) catch return;
        deleteQuiet(io, dir, seg_name);
    }
}

fn deleteQuiet(io: std.Io, dir: std.Io.Dir, name: []const u8) void {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.debug.print("jlink stage cleanup ({s}): {s}\n", .{ name, @errorName(err) }),
    };
}

fn writeExclusive(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

pub fn hasFlashFailure(output: []const u8) bool {
    return std.mem.indexOf(u8, output, "Error while programming") != null or
        std.mem.indexOf(u8, output, "Verification failed") != null or
        std.mem.indexOf(u8, output, "Cannot download") != null or
        std.mem.indexOf(u8, output, "Failed to download") != null;
}

fn randomId(io: std.Io) u64 {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    return std.mem.readInt(u64, &nonce, .little);
}

pub fn parseSerial(text: []const u8) !u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r ");
        if (std.mem.startsWith(u8, line, "S/N: ")) {
            return std.fmt.parseInt(u64, line["S/N: ".len..], 10) catch return error.BadIdentity;
        }
    }
    return error.NoProbe;
}

fn script(
    io: std.Io,
    tool: Tool,
    tag: []const u8,
    commands: []const u8,
    extra: []const []const u8,
    text: []u8,
) !run_tool.Result {
    var name_buffer: [96]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "jlink-{s}-{x}.jlink", .{ tag, randomId(io) });
    var dir = try std.Io.Dir.cwd().openDir(io, tool.scratch, .{});
    defer dir.close(io);
    try writeExclusive(io, dir, name, commands);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}{c}{s}", .{ tool.scratch, std.fs.path.sep, name });
    var argv: [24][]const u8 = undefined;
    const head = [_][]const u8{ tool.program, "-NoGui", "1", "-ExitOnError", "1" };
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..extra.len], extra);
    const tail = head.len + extra.len;
    argv[tail] = "-CommandFile";
    argv[tail + 1] = path;
    const outcome = runBoundedScript(io, tool, argv[0 .. tail + 2], text);
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    return outcome;
}

fn runBoundedScript(
    io: std.Io,
    tool: Tool,
    argv: []const []const u8,
    text: []u8,
) !run_tool.Result {
    if (builtin.os.tag != .macos) {
        return run_tool.runWithCancel(io, argv, text, tool.timeout_ms, tool.cancel);
    }
    var attempt: u8 = 0;
    while (true) : (attempt += 1) {
        if (tool.cancel) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        // macOS J-Link V9.70 background threads can fault or stall before SWD
        // connect when invocations run back-to-back; space and retry pre-SWD fails.
        const delay_ms: u32 = if (attempt == 0) 50 else 200;
        try std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake);
        @memset(text, 0);
        const outcome = run_tool.runWithCancel(io, argv, text, tool.timeout_ms, tool.cancel);
        if (attempt >= 2 or !preSwdFailure(outcome, text)) return outcome;
    }
}

fn preSwdFailure(outcome: anyerror!run_tool.Result, text: []const u8) bool {
    if (outcome) |res| {
        return res.code < 0 and std.mem.indexOf(u8, res.output, "Connecting to target") == null;
    } else |err| switch (err) {
        error.ProbeTimeout => {
            const len = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
            return std.mem.indexOf(u8, text[0..len], "Connecting to target") == null;
        },
        else => return false,
    }
}

test "commander selects by padded USB serial and refuses wrong CPUID before state change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const program = try writeFakeTool(&tmp, alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };

    var seen: [4]emu_list.Probe = undefined;
    var text: [4096]u8 = undefined;
    const listed = try commander.list(io, tool, &seen, &text);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(@as(u64, 1083322193), listed[0].serial);

    try std.testing.expectError(
        error.WrongCore,
        commander.operate(io, tool, 1083322193, "Cortex-M33", 0x410FD214, .reset, &text),
    );
    const scripts_after_refuse = try tmp.dir.readFileAlloc(io, "scripts.log", alloc, .limited(4096));
    defer alloc.free(scripts_after_refuse);
    try std.testing.expect(std.mem.indexOf(u8, scripts_after_refuse, "\nr\n") == null);

    const outcome = try commander.operate(io, tool, 1083322193, "Cortex-M85", 0x410FD232, .registers, &text);
    try std.testing.expectEqual(@as(u32, 0x02000996), outcome.registers.?.pc);
    const calls = try tmp.dir.readFileAlloc(io, "calls.log", alloc, .limited(4096));
    defer alloc.free(calls);
    try std.testing.expect(std.mem.indexOf(u8, calls, "001083322193") != null);
}

test "commander flashAndVerify programs verifies cleans scratch files and refuses failed verify" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const program = try writeFakeTool(&tmp, alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };

    var elf_buf: [256]u8 = undefined;
    const elf = makeArmElf(0x0200_0000, "firmware-bytes", &elf_buf);
    var text: [8192]u8 = undefined;

    // Wrong flash window fails before touching JLink.
    try std.testing.expectError(
        error.AddressOutOfRange,
        commander.flashAndVerify(io, tool, 1083322193, "R7FA4T1BB", 0x410FD214, 0x0000_0000, 0x0004_0000, elf, &text),
    );

    const flashed = try commander.flashAndVerify(
        io,
        tool,
        1083322193,
        "R7FA8E1AF",
        0x410FD232,
        0x0200_0000,
        0x0010_0000,
        elf,
        &text,
    );
    try std.testing.expectEqual(@as(usize, 1), flashed.segments);
    try std.testing.expectEqual(@as(usize, 14), flashed.bytes);

    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "flash-"));
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "fail_verify", .data = "1" });
    try std.testing.expectError(
        error.VerifyFailed,
        commander.flashAndVerify(io, tool, 1083322193, "R7FA8E1AF", 0x410FD232, 0x0200_0000, 0x0010_0000, elf, &text),
    );
}

test "commander retries once on macOS pre-SWD signal termination" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const script_val =
        "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\n" ++
        "if [ ! -f \"$dir/crashed_once\" ]; then\n" ++
        "  touch \"$dir/crashed_once\"\n" ++
        "  printf 'S/N: 1083322193\\n'\n" ++
        "  kill -TERM $$\n" ++
        "fi\n" ++
        "printf 'S/N: 1083322193\\nE000ED00 = 410FD232 \\n'\n";
    const file = try tmp.dir.createFile(io, "flaky_jlink.sh", .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script_val);
    const program = try tmp.dir.realPathFileAlloc(io, "flaky_jlink.sh", alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };
    var text: [4096]u8 = undefined;
    const found = try commander.identify(io, tool, 1083322193, "R7FA8E1AF", &text);
    try std.testing.expectEqual(@as(u64, 1083322193), found.serial);
    try std.testing.expectEqual(@as(u32, 0x410FD232), found.cpuid);
}

test "commander defaults to ra8_probe backend for list, identify, operate, and flashAndVerify" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const program = try writeFakeRa8Probe(&tmp, alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };
    try std.testing.expect(tool.isRa8Probe());

    var seen: [4]emu_list.Probe = undefined;
    var text: [8192]u8 = undefined;
    const listed = try commander.list(io, tool, &seen, &text);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(@as(u64, 1083322193), listed[0].serial);

    try std.testing.expectError(
        error.WrongCore,
        commander.operate(io, tool, 1083322193, "Cortex-M33", 0x410FD214, .reset, &text),
    );
    const outcome = try commander.operate(io, tool, 1083322193, "R7FA8E1AF", 0x410FD232, .registers, &text);
    try std.testing.expectEqual(@as(u32, 0x02000996), outcome.registers.?.pc);
    try std.testing.expectEqual(@as(u32, 0x22000610), outcome.registers.?.sp);

    var elf_buf: [256]u8 = undefined;
    const elf = makeArmElf(0x0200_0000, "firmware-bytes", &elf_buf);
    const flashed = try commander.flashAndVerify(
        io,
        tool,
        1083322193,
        "R7FA8E1AF",
        0x410FD232,
        0x0200_0000,
        0x0010_0000,
        elf,
        &text,
    );
    try std.testing.expectEqual(@as(usize, 1), flashed.segments);
    try std.testing.expectEqual(@as(usize, 14), flashed.bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "fail_verify", .data = "1" });
    try std.testing.expectError(
        error.VerifyFailed,
        commander.flashAndVerify(io, tool, 1083322193, "R7FA8E1AF", 0x410FD232, 0x0200_0000, 0x0010_0000, elf, &text),
    );
}

const commander = @This();

fn makeArmElf(paddr: u32, payload: []const u8, out: []u8) []const u8 {
    @memset(out[0..84], 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], 2, .little);
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], paddr | 1, .little);
    std.mem.writeInt(u32, out[28..32], 52, .little);
    std.mem.writeInt(u16, out[40..42], 52, .little);
    std.mem.writeInt(u16, out[42..44], 32, .little);
    std.mem.writeInt(u16, out[44..46], 1, .little);
    std.mem.writeInt(u32, out[52..56], 1, .little);
    std.mem.writeInt(u32, out[56..60], 84, .little);
    std.mem.writeInt(u32, out[60..64], paddr, .little);
    std.mem.writeInt(u32, out[64..68], paddr, .little);
    std.mem.writeInt(u32, out[68..72], @intCast(payload.len), .little);
    std.mem.writeInt(u32, out[72..76], @intCast(payload.len), .little);
    @memcpy(out[84..][0..payload.len], payload);
    return out[0 .. 84 + payload.len];
}

fn writeFakeTool(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    const io = std.testing.io;
    if (builtin.os.tag == .windows) {
        const script_text =
            "@echo off\r\n" ++
            "if \"%~5\"==\"-CommandFile\" (\r\n" ++
            "  echo J-Link[0]: Connection: USB, Serial number: 1083322193, ProductName: J-Link-OB-RA4M2\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "set \"dir=%~dp0\"\r\n" ++
            "echo %~6>>\"%dir%calls.log\"\r\n" ++
            ":next\r\n" ++
            "if \"%~2\"==\"\" goto last\r\n" ++
            "shift\r\n" ++
            "goto next\r\n" ++
            ":last\r\n" ++
            "type \"%~1\" >>\"%dir%scripts.log\"\r\n" ++
            "echo S/N: 1083322193\r\n" ++
            "echo E000ED00 = 410FD232 \r\n" ++
            "echo PC = 02000996, CycleCnt = 00000010\r\n" ++
            "echo SP(R13)= 22000610, MSP= 22000610\r\n" ++
            "if not exist \"%dir%fail_verify\" echo Verify successful.\r\n" ++
            "exit /b 0\r\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "fake_jlink.cmd", .data = script_text });
        return tmp.dir.realPathFileAlloc(io, "fake_jlink.cmd", alloc);
    }
    const script_text =
        "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\n" ++
        "if [ \"$5\" = \"-CommandFile\" ]; then\n" ++
        "  printf 'J-Link[0]: Connection: USB, Serial number: 1083322193, ProductName: J-Link-OB-RA4M2\\n'\n" ++
        "  exit 0\n" ++
        "fi\n" ++
        "printf '%s\\n' \"$6\" >> \"$dir/calls.log\"\n" ++
        "eval \"last=\\${$#}\"\n" ++
        "cat \"$last\" >> \"$dir/scripts.log\"\n" ++
        "printf 'S/N: 1083322193\\nE000ED00 = 410FD232 \\nPC = 02000996, CycleCnt = 1\\nSP(R13)= 22000610\\n'\n" ++
        "if [ ! -f \"$dir/fail_verify\" ]; then printf 'Verify successful.\\n'; fi\n";
    const file = try tmp.dir.createFile(io, "fake_jlink.sh", .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script_text);
    return tmp.dir.realPathFileAlloc(io, "fake_jlink.sh", alloc);
}

fn writeFakeRa8Probe(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    const io = std.testing.io;
    if (builtin.os.tag == .windows) {
        const script_text =
            "@echo off\r\n" ++
            "set \"dir=%~dp0\"\r\n" ++
            "if \"%~1\"==\"list\" (\r\n" ++
            "  echo {\"status\":\"OK\",\"count\":1,\"probes\":[{\"serial\":\"001083322193\",\"product\":\"J-Link OB-RA4M2\"}]}\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%~1\"==\"info\" (\r\n" ++
            "  echo {\"status\":\"PASS\",\"cpuid\":1091555890,\"pnr\":\"R7FA8E1AFDCFB\"}\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%~1\"==\"reset\" (\r\n" ++
            "  echo {\"status\":\"OK\",\"halted\":false}\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%~1\"==\"flash\" goto do_flash\r\n" ++
            "if \"%~2\"==\"write32\" (\r\n" ++
            "  if \"%~3\"==\"0xE000EDF4\" echo %~4>\"%dir%reg.sel\"\r\n" ++
            "  echo {\"status\":\"OK\",\"op\":\"write32\",\"words\":[0]}\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if \"%~2\"==\"read32\" goto do_read32\r\n" ++
            "exit /b 1\r\n" ++
            ":do_flash\r\n" ++
            "if exist \"%dir%fail_verify\" exit /b 5\r\n" ++
            "echo {\"status\":\"OK\",\"verified\":true}\r\n" ++
            "exit /b 0\r\n" ++
            ":do_read32\r\n" ++
            "set /p sel=<\"%dir%reg.sel\"\r\n" ++
            "if \"%sel%\"==\"13\" (echo {\"status\":\"OK\",\"op\":\"read32\",\"words\":[570426896]}) else (echo {\"status\":\"OK\",\"op\":\"read32\",\"words\":[33556886]})\r\n" ++
            "exit /b 0\r\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "fake_ra8_probe.cmd", .data = script_text });
        return tmp.dir.realPathFileAlloc(io, "fake_ra8_probe.cmd", alloc);
    }
    const script_text =
        "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\n" ++
        "case \"$1\" in\n" ++
        "  list) printf '{\"status\":\"OK\",\"count\":1,\"probes\":[{\"serial\":\"001083322193\",\"product\":\"J-Link OB-RA4M2\"}]}\\n'; exit 0 ;;\n" ++
        "  info) printf '{\"status\":\"PASS\",\"cpuid\":1091555890,\"pnr\":\"R7FA8E1AFDCFB\"}\\n'; exit 0 ;;\n" ++
        "  reset) printf '{\"status\":\"OK\",\"halted\":false}\\n'; exit 0 ;;\n" ++
        "  flash)\n" ++
        "    if [ -f \"$dir/fail_verify\" ]; then exit 5; fi\n" ++
        "    printf '{\"status\":\"OK\",\"verified\":true}\\n'; exit 0 ;;\n" ++
        "  memprobe)\n" ++
        "    if [ \"$2\" = \"write32\" ]; then\n" ++
        "      if [ \"$3\" = \"0xE000EDF4\" ]; then printf '%s' \"$4\" > \"$dir/reg.sel\"; fi\n" ++
        "      printf '{\"status\":\"OK\",\"op\":\"write32\",\"words\":[0]}\\n'; exit 0\n" ++
        "    fi\n" ++
        "    sel=$(cat \"$dir/reg.sel\" 2>/dev/null || echo 15)\n" ++
        "    if [ \"$sel\" = \"13\" ]; then printf '{\"status\":\"OK\",\"op\":\"read32\",\"words\":[570426896]}\\n'; else printf '{\"status\":\"OK\",\"op\":\"read32\",\"words\":[33556886]}\\n'; fi\n" ++
        "    exit 0 ;;\n" ++
        "esac\n" ++
        "exit 1\n";
    const file = try tmp.dir.createFile(io, "fake_ra8_probe.sh", .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script_text);
    return tmp.dir.realPathFileAlloc(io, "fake_ra8_probe.sh", alloc);
}
