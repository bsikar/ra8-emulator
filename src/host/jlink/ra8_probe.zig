//! Native `ra8_probe` CLI backend for probe discovery, non-halting identity
//! checks, CoreSight debug actions, MRAM/flash programming + verification,
//! and RAM symbol counter observation. Replaces SEGGER `JLinkExe` as the
//! default backend while keeping legacy J-Link Commander available on demand.
const builtin = @import("builtin");
const std = @import("std");

const emu_list = @import("emu_list.zig");
const identity = @import("identity.zig");
const run_tool = @import("run.zig");
const targets = @import("../targets.zig");

pub const default_program: []const u8 = if (builtin.os.tag == .windows) "ra8_probe.exe" else "ra8_probe";
pub const legacy_jlink_program: []const u8 = if (builtin.os.tag == .windows) "JLink.exe" else "JLinkExe";

pub const Backend = enum { auto, ra8_probe, jlink };
pub const ResolvedBackend = enum { ra8_probe, jlink };

pub const ExecConfig = struct {
    program: []const u8,
    scratch: []const u8,
    timeout_ms: u32 = 15_000,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const MemprobeParams = struct {
    serial: u64,
    device: []const u8,
    elf: []const u8,
    symbol_name: []const u8,
    min_advance: u32,
    seconds: u32,
    failure_name: ?[]const u8 = null,
    max_failure_advance: u32 = 0,
};

pub const MemprobeResult = struct {
    before: u32,
    after: u32,
    delta: u32,
    flashed_segments: usize,
    skipped_option_segments: usize,
    failure_before: ?u32 = null,
    failure_after: ?u32 = null,
    failure_delta: ?u32 = null,
};

const dhcsr_addr = "0xE000EDF0";
const dcrsr_addr = "0xE000EDF4";
const dcrdr_addr = "0xE000EDF8";
const dhcsr_halt = "0xA05F0003";
const dhcsr_step = "0xA05F0005";
const dhcsr_resume = "0xA05F0001";

const FlashJson = struct { status: []const u8 = "", verified: bool = false };
const Mem32Json = struct { status: []const u8 = "", words: []const u32 = &.{} };
const MemprobeJson = struct {
    status: []const u8 = "",
    serial: u64 = 0,
    before: u32 = 0,
    after: u32 = 0,
    delta: u32 = 0,
    flashed_segments: usize = 0,
    skipped_option_segments: usize = 0,
    failure_before: ?u32 = null,
    failure_after: ?u32 = null,
    failure_delta: ?u32 = null,
};

pub fn resolveBackend(backend: Backend, program: []const u8) ResolvedBackend {
    return switch (backend) {
        .ra8_probe => .ra8_probe,
        .jlink => .jlink,
        .auto => if (isLegacyJlink(program)) .jlink else .ra8_probe,
    };
}

pub fn isLegacyJlink(program: []const u8) bool {
    return std.ascii.findIgnoreCase(std.fs.path.basename(program), "jlink") != null;
}

/// Maps a board ID, MCU part number, or legacy J-Link device name to a
/// canonical `ra8_probe` `--target` identifier, or null for generic cores.
pub fn mapTarget(device: []const u8) ?[]const u8 {
    if (std.ascii.findIgnoreCase(device, "a8d2") != null) return "ra8d2";
    if (std.ascii.findIgnoreCase(device, "a8p1") != null) return "ra8p1";
    if (std.ascii.findIgnoreCase(device, "a8e1") != null) return "ra8e1";
    if (std.ascii.findIgnoreCase(device, "a4t1") != null) return "ra4t1";
    return null;
}

pub fn list(io: std.Io, cfg: ExecConfig, out: []emu_list.Probe, text: []u8) ![]emu_list.Probe {
    const argv = [_][]const u8{ cfg.program, "list", "--json" };
    const result = try run_tool.runWithCancel(io, &argv, text, cfg.timeout_ms, cfg.cancel);
    try checkExitCode(result.code);
    return emu_list.parseRa8ProbeJson(result.output, out);
}

pub fn identifyPart(io: std.Io, cfg: ExecConfig, serial: u64, part_addr: ?u32, text: []u8) !identity.Identity {
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    const argv = [_][]const u8{ cfg.program, "info", "--serial", usb, "--speed", "1000", "--json" };
    const result = try run_tool.runWithCancel(io, &argv, text, cfg.timeout_ms, cfg.cancel);
    try checkExitCode(result.code);
    return identity.parseRa8ProbeInfo(result.output, serial, part_addr != null);
}

pub fn operate(
    io: std.Io,
    cfg: ExecConfig,
    serial: u64,
    device: []const u8,
    action: targets.Action,
    text: []u8,
) !?identity.Registers {
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    const target_opt = mapTarget(device);
    return switch (action) {
        .reset => {
            try runReset(io, cfg, usb, target_opt, text);
            return null;
        },
        .@"resume" => {
            try write32(io, cfg, usb, target_opt, dhcsr_addr, dhcsr_resume, text);
            return null;
        },
        .registers, .halt => {
            try write32(io, cfg, usb, target_opt, dhcsr_addr, dhcsr_halt, text);
            return try readCoreRegisters(io, cfg, usb, target_opt, text);
        },
        .step => {
            try write32(io, cfg, usb, target_opt, dhcsr_addr, dhcsr_halt, text);
            try write32(io, cfg, usb, target_opt, dhcsr_addr, dhcsr_step, text);
            return try readCoreRegisters(io, cfg, usb, target_opt, text);
        },
        .flash, .uart => error.Unsupported,
    };
}

pub fn flashAndVerify(
    io: std.Io,
    cfg: ExecConfig,
    serial: u64,
    device: []const u8,
    elf: []const u8,
    text: []u8,
) !void {
    const target = mapTarget(device) orelse return error.Unsupported;
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(serial, &digits);
    var stage = try StageElf.init(io, cfg.scratch, "flash", usb, elf);
    defer stage.deinit(io);
    const argv = [_][]const u8{
        cfg.program, "flash", stage.path(), "--target", target,
        "--serial",  usb,     "--speed",    "1000",     "--verify",
        "--json",
    };
    const result = try run_tool.runWithCancel(io, &argv, text, @max(cfg.timeout_ms, 45_000), cfg.cancel);
    if (result.code == 5) return error.VerifyFailed;
    if (result.code == 4) return error.NoProbe;
    if (result.code == 6) return error.ProbeTimeout;
    if (result.code != 0) return error.FlashFailed;
    var fba_buf: [4096]u8 = undefined;
    const rec = parseJson(FlashJson, result.output, &fba_buf) orelse return error.FlashFailed;
    if (!std.mem.eql(u8, rec.status, "OK")) return error.FlashFailed;
    if (!rec.verified) return error.VerifyFailed;
}

pub fn runMemprobe(io: std.Io, cfg: ExecConfig, params: MemprobeParams, text: []u8) !MemprobeResult {
    const target = mapTarget(params.device) orelse return error.Unsupported;
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(params.serial, &digits);
    var stage = try StageElf.init(io, cfg.scratch, "memprobe", usb, params.elf);
    defer stage.deinit(io);

    var min_buf: [16]u8 = undefined;
    var sec_buf: [16]u8 = undefined;
    var fail_buf: [16]u8 = undefined;
    var argv: [22][]const u8 = undefined;
    const slice = buildMemprobeArgv(&argv, cfg.program, target, usb, stage.path(), params, .{
        try std.fmt.bufPrint(&min_buf, "{d}", .{params.min_advance}),
        try std.fmt.bufPrint(&sec_buf, "{d}", .{params.seconds}),
        try std.fmt.bufPrint(&fail_buf, "{d}", .{params.max_failure_advance}),
    });

    const timeout_ms = @max(cfg.timeout_ms, (params.seconds + 45) * 1000);
    @memset(text, 0);
    const result = try run_tool.runWithCancel(io, slice, text, timeout_ms, cfg.cancel);
    if (result.code != 0) return mapMemprobeFailure(result.code, result.output);
    return parseMemprobeReceipt(result.output, params);
}

fn buildMemprobeArgv(
    argv: *[22][]const u8,
    program: []const u8,
    target: []const u8,
    usb: []const u8,
    elf_path: []const u8,
    params: MemprobeParams,
    nums: [3][]const u8,
) []const []const u8 {
    const base = [_][]const u8{
        program,         "memprobe", "--target",  target,
        "--serial",      usb,        "--speed",   "1000",
        "--elf",         elf_path,   "--symbol",  params.symbol_name,
        "--min-advance", nums[0],    "--seconds", nums[1],
    };
    @memcpy(argv[0..base.len], &base);
    var len: usize = base.len;
    if (params.failure_name) |fail_name| {
        const extra = [_][]const u8{ "--failure-symbol", fail_name, "--max-failure-advance", nums[2] };
        @memcpy(argv[len..][0..extra.len], &extra);
        len += extra.len;
    }
    argv[len] = "--json";
    return argv[0 .. len + 1];
}

fn mapMemprobeFailure(code: i32, output: []const u8) anyerror {
    if (code == 4) return error.NoProbe;
    if (code == 5) return error.VerifyFailed;
    if (code == 6) return error.ProbeTimeout;
    if (std.mem.indexOf(u8, output, "failure counter delta") != null) return error.FailureCounterAdvanced;
    if (std.mem.indexOf(u8, output, "counter delta") != null) return error.ProgressTooSmall;
    if (std.mem.indexOf(u8, output, "verify mismatch") != null) return error.VerifyFailed;
    if (std.mem.indexOf(u8, output, "memprobe flash:") != null) return error.FlashFailed;
    return error.ProbeToolFailed;
}

fn parseMemprobeReceipt(output: []const u8, params: MemprobeParams) !MemprobeResult {
    var fba_buf: [8192]u8 = undefined;
    const rec = parseJson(MemprobeJson, output, &fba_buf) orelse return error.BadMemProbe;
    if (!std.mem.eql(u8, rec.status, "PASS")) return error.BadMemProbe;
    if (rec.serial != 0 and rec.serial != params.serial) return error.WrongProbe;
    if (rec.delta < params.min_advance) return error.ProgressTooSmall;
    if (params.failure_name != null) {
        const fail_delta = rec.failure_delta orelse return error.BadMemProbe;
        if (fail_delta > params.max_failure_advance) return error.FailureCounterAdvanced;
    }
    return .{
        .before = rec.before,
        .after = rec.after,
        .delta = rec.delta,
        .flashed_segments = rec.flashed_segments,
        .skipped_option_segments = rec.skipped_option_segments,
        .failure_before = rec.failure_before,
        .failure_after = rec.failure_after,
        .failure_delta = rec.failure_delta,
    };
}

fn runReset(io: std.Io, cfg: ExecConfig, usb: []const u8, target_opt: ?[]const u8, text: []u8) !void {
    var argv: [10][]const u8 = undefined;
    var len: usize = 2;
    argv[0] = cfg.program;
    argv[1] = "reset";
    if (target_opt) |t| {
        argv[len] = "--target";
        argv[len + 1] = t;
        len += 2;
    }
    const tail = [_][]const u8{ "--serial", usb, "--speed", "1000", "--run", "--json" };
    @memcpy(argv[len..][0..tail.len], &tail);
    const result = try run_tool.runWithCancel(io, argv[0 .. len + tail.len], text, cfg.timeout_ms, cfg.cancel);
    try checkExitCode(result.code);
}

fn readCoreRegisters(
    io: std.Io,
    cfg: ExecConfig,
    usb: []const u8,
    target_opt: ?[]const u8,
    text: []u8,
) !identity.Registers {
    try write32(io, cfg, usb, target_opt, dcrsr_addr, "13", text);
    const sp = try read32(io, cfg, usb, dcrdr_addr, text);
    try write32(io, cfg, usb, target_opt, dcrsr_addr, "15", text);
    const pc = try read32(io, cfg, usb, dcrdr_addr, text);
    return .{ .pc = pc, .sp = sp };
}

fn write32(
    io: std.Io,
    cfg: ExecConfig,
    usb: []const u8,
    target_opt: ?[]const u8,
    addr: []const u8,
    val: []const u8,
    text: []u8,
) !void {
    var argv: [12][]const u8 = undefined;
    const base = [_][]const u8{ cfg.program, "memprobe", "write32", addr, val, "--serial", usb, "--speed", "1000" };
    @memcpy(argv[0..base.len], &base);
    var len: usize = base.len;
    if (target_opt) |t| {
        argv[len] = "--target";
        argv[len + 1] = t;
        len += 2;
    }
    argv[len] = "--json";
    const result = try run_tool.runWithCancel(io, argv[0 .. len + 1], text, cfg.timeout_ms, cfg.cancel);
    try checkExitCode(result.code);
}

fn read32(io: std.Io, cfg: ExecConfig, usb: []const u8, addr: []const u8, text: []u8) !u32 {
    const argv = [_][]const u8{
        cfg.program, "memprobe", "read32", addr, "1", "--serial", usb, "--speed", "1000", "--json",
    };
    const result = try run_tool.runWithCancel(io, &argv, text, cfg.timeout_ms, cfg.cancel);
    try checkExitCode(result.code);
    const line = extractJsonLine(result.output) orelse return error.BadRegisters;
    var fba_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(
        Mem32Json,
        fba.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch return error.BadRegisters;
    if (!std.mem.eql(u8, parsed.value.status, "OK") or parsed.value.words.len == 0) return error.BadRegisters;
    return parsed.value.words[0];
}

fn parseJson(comptime T: type, output: []const u8, fba_buf: []u8) ?T {
    const line = extractJsonLine(output) orelse return null;
    var fba = std.heap.FixedBufferAllocator.init(fba_buf);
    const parsed = std.json.parseFromSlice(
        T,
        fba.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    return parsed.value;
}

fn checkExitCode(code: i32) !void {
    if (code == 0) return;
    if (code == 4) return error.NoProbe;
    if (code == 6) return error.ProbeTimeout;
    return error.ProbeToolFailed;
}

fn extractJsonLine(output: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len >= 2 and line[0] == '{' and line[line.len - 1] == '}') found = line;
    }
    return found;
}

const StageElf = struct {
    dir: std.Io.Dir,
    name_buf: [96]u8 = undefined,
    name_len: usize = 0,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    fn init(io: std.Io, scratch: []const u8, prefix: []const u8, usb: []const u8, elf: []const u8) !StageElf {
        var self: StageElf = .{ .dir = try std.Io.Dir.cwd().openDir(io, scratch, .{}) };
        errdefer self.dir.close(io);
        var nonce: [8]u8 = undefined;
        io.random(&nonce);
        const id = std.mem.readInt(u64, &nonce, .little);
        const name = try std.fmt.bufPrint(&self.name_buf, "{s}-{s}-{x}.elf", .{ prefix, usb, id });
        self.name_len = name.len;
        const file = try self.dir.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, elf);
        const full = try std.fmt.bufPrint(&self.path_buf, "{s}{c}{s}", .{ scratch, std.fs.path.sep, name });
        self.path_len = full.len;
        return self;
    }

    fn path(self: *const StageElf) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn deinit(self: *StageElf, io: std.Io) void {
        self.dir.deleteFile(io, self.name_buf[0..self.name_len]) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.print("ra8_probe stage cleanup: {s}\n", .{@errorName(err)}),
        };
        self.dir.close(io);
    }
};

test "resolveBackend defaults to ra8_probe and detects legacy JLink binaries" {
    try std.testing.expectEqual(ResolvedBackend.ra8_probe, resolveBackend(.auto, "ra8_probe"));
    try std.testing.expectEqual(ResolvedBackend.ra8_probe, resolveBackend(.auto, "/usr/local/bin/ra8_probe"));
    try std.testing.expectEqual(ResolvedBackend.ra8_probe, resolveBackend(.auto, "C:\\bin\\ra8_probe.exe"));
    try std.testing.expectEqual(ResolvedBackend.jlink, resolveBackend(.auto, "JLinkExe"));
    try std.testing.expectEqual(ResolvedBackend.jlink, resolveBackend(.auto, "JLink.exe"));
    try std.testing.expectEqual(ResolvedBackend.jlink, resolveBackend(.auto, "/tmp/fake_jlink.sh"));
    try std.testing.expectEqual(ResolvedBackend.ra8_probe, resolveBackend(.ra8_probe, "JLinkExe"));
    try std.testing.expectEqual(ResolvedBackend.jlink, resolveBackend(.jlink, "ra8_probe"));
}

test "mapTarget resolves board IDs, Renesas part numbers, and J-Link device strings" {
    try std.testing.expectEqualStrings("ra8d2", mapTarget("R7KA8D2KF_CPU0").?);
    try std.testing.expectEqualStrings("ra8d2", mapTarget("ek-ra8d2").?);
    try std.testing.expectEqualStrings("ra8p1", mapTarget("R7KA8P1KFLCAC").?);
    try std.testing.expectEqualStrings("ra8e1", mapTarget("R7FA8E1AF").?);
    try std.testing.expectEqualStrings("ra8e1", mapTarget("fpb-ra8e1").?);
    try std.testing.expectEqualStrings("ra4t1", mapTarget("R7FA4T1BB").?);
    try std.testing.expect(mapTarget("Cortex-M85") == null);
    try std.testing.expect(mapTarget("Cortex-M33") == null);
}
