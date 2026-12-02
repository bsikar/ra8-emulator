//! Physical J-Link flash/verify and bounded RAM symbol counter observation.
//! Validates every `PT_LOAD` segment, programs only flash-window segments via
//! `loadbin`/`verifybin` (skipping explicitly listed option-setting regions so
//! SWD option-byte RAMCode cannot stall), resets, and compares `mem32` samples.
const std = @import("std");

const commander = @import("commander.zig");
const elf_image = @import("elf_image.zig");
const emu_list = @import("emu_list.zig");
const identity = @import("identity.zig");

pub const AddrRange = struct {
    base: u32,
    size: u32,
};

pub const FailureProbe = struct {
    name: []const u8,
    addr: u32,
    max_advance: u32,
};

pub const Request = struct {
    serial: u64,
    device: []const u8,
    cpuid: u32,
    part: commander.PartSpec = .{},
    flash_base: u32,
    flash_size: u32,
    option_regions: []const AddrRange = &.{},
    elf: []const u8,
    symbol_name: []const u8,
    symbol_addr: u32,
    min_advance: u32 = 5,
    seconds: u32 = 3,
    failure: ?FailureProbe = null,
};

pub const FilterResult = struct {
    count: usize,
    total_bytes: usize,
    skipped_option_segments: usize,
};

pub const Outcome = struct {
    identity: identity.Identity,
    elf_sha256: [64]u8,
    flashed_segments: usize,
    flashed_bytes: usize,
    skipped_option_segments: usize,
    before: u32,
    after: u32,
    delta: u32,
    failure_before: ?u32 = null,
    failure_after: ?u32 = null,
    failure_delta: ?u32 = null,
};

pub const MemPair = struct {
    before: u32,
    after: u32,
};

pub fn deltaU32(before: u32, after: u32) u32 {
    return after -% before;
}

pub fn filterFlashSegments(
    segments: []const elf_image.Segment,
    flash_base: u32,
    flash_size: u32,
    option_regions: []const AddrRange,
    out: *[elf_image.max_segments]elf_image.Segment,
) !FilterResult {
    if (flash_size == 0) return error.InvalidFlashWindow;
    _ = std.math.add(u32, flash_base, flash_size) catch return error.InvalidFlashWindow;
    var count: usize = 0;
    var total_bytes: usize = 0;
    var skipped: usize = 0;
    for (segments) |seg| {
        if (inRange(seg.paddr, seg.bytes.len, flash_base, flash_size)) {
            if (count == elf_image.max_segments) return error.TooManySegments;
            out[count] = seg;
            count += 1;
            total_bytes += seg.bytes.len;
        } else if (inAnyRange(seg.paddr, seg.bytes.len, option_regions)) {
            skipped += 1;
        } else {
            return error.AddressOutOfRange;
        }
    }
    if (count == 0 or total_bytes == 0) return error.EmptyLoadImage;
    return .{
        .count = count,
        .total_bytes = total_bytes,
        .skipped_option_segments = skipped,
    };
}

fn inAnyRange(paddr: u32, len: usize, ranges: []const AddrRange) bool {
    for (ranges) |r| {
        if (inRange(paddr, len, r.base, r.size)) return true;
    }
    return false;
}

fn inRange(paddr: u32, len: usize, base: u32, size: u32) bool {
    if (size == 0) return false;
    const end = std.math.add(u32, base, size) catch return false;
    const len_u32 = std.math.cast(u32, len) orelse return false;
    const seg_end = std.math.add(u32, paddr, len_u32) catch return false;
    return paddr >= base and seg_end <= end;
}

pub fn parseMem32Pair(output: []const u8, addr: u32) !MemPair {
    var upper_buf: [16]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&upper_buf, "{X:0>8} = ", .{addr});
    var first: ?u32 = null;
    var second: ?u32 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r ");
        if (line.len < prefix.len + 8) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) continue;
        const word = std.mem.trim(u8, line[prefix.len..], " ");
        if (word.len < 8) return error.BadMemProbe;
        const val = std.fmt.parseInt(u32, word[0..8], 16) catch return error.BadMemProbe;
        if (first == null) {
            first = val;
        } else if (second == null) {
            second = val;
        } else {
            return error.BadMemProbe;
        }
    }
    return .{
        .before = first orelse return error.BadMemProbe,
        .after = second orelse return error.BadMemProbe,
    };
}

/// Validates probe identity, programs & verifies flash-window segments, and
/// checks that the target counter advances within `[min_advance, ...]`.
pub fn run(io: std.Io, tool: commander.Tool, req: Request, text: []u8) !Outcome {
    if (req.seconds == 0 or req.seconds > 300) return error.InvalidObservationWindow;
    var all_segs: [elf_image.max_segments]elf_image.Segment = undefined;
    const summary = try elf_image.parse(req.elf, &all_segs);
    var flash_segs: [elf_image.max_segments]elf_image.Segment = undefined;
    const filtered = try filterFlashSegments(
        summary.segments,
        req.flash_base,
        req.flash_size,
        req.option_regions,
        &flash_segs,
    );
    const sha256 = elf_image.sha256Hex(req.elf);

    const part_addr: ?u32 = if (req.part.addr != 0) req.part.addr else null;
    const found = try commander.identifyPart(io, tool, req.serial, req.device, part_addr, text);
    try identity.checkWithPart(found, req.serial, req.cpuid, req.part.expected);

    try flashSegments(io, tool, req, flash_segs[0..filtered.count], text);
    return observe(io, tool, req, found, sha256, filtered, text);
}

fn flashSegments(
    io: std.Io,
    tool: commander.Tool,
    req: Request,
    segments: []const elf_image.Segment,
    text: []u8,
) !void {
    var digits: [20]u8 = undefined;
    const usb = emu_list.format(req.serial, &digits);
    const id = commander.uniqueStageId(io);
    var dir = try std.Io.Dir.cwd().openDir(io, tool.scratch, .{});
    defer dir.close(io);
    defer cleanBinStage(io, dir, usb, id, segments.len);

    var cmd_buf: [8192]u8 = undefined;
    const commands = try stageBinCommands(io, dir, tool.scratch, usb, id, segments, &cmd_buf);
    var flash_tool = tool;
    flash_tool.timeout_ms = @max(tool.timeout_ms, 45_000);
    @memset(text, 0);
    const result = try commander.runCommands(io, flash_tool, req.serial, req.device, commands, text);
    if (result.code != 0 or commander.hasFlashFailure(result.output)) return error.FlashFailed;
    if ((try commander.parseSerial(result.output)) != req.serial) return error.WrongProbe;
    if (std.mem.count(u8, result.output, "Verify successful.") != segments.len) return error.VerifyFailed;
}

fn observe(
    io: std.Io,
    tool: commander.Tool,
    req: Request,
    found: identity.Identity,
    sha256: [64]u8,
    filtered: FilterResult,
    text: []u8,
) !Outcome {
    var cmd_buf: [512]u8 = undefined;
    const commands = try formatObserveCommands(req, &cmd_buf);
    var obs_tool = tool;
    obs_tool.timeout_ms = @max(tool.timeout_ms, (req.seconds + 30) * 1000);
    @memset(text, 0);
    const result = try commander.runCommands(io, obs_tool, req.serial, req.device, commands, text);
    if (result.code != 0) return error.ProbeToolFailed;
    if ((try commander.parseSerial(result.output)) != req.serial) return error.WrongProbe;

    const primary = try parseMem32Pair(result.output, req.symbol_addr);
    const delta = deltaU32(primary.before, primary.after);
    if (delta < req.min_advance) return error.ProgressTooSmall;

    var out: Outcome = .{
        .identity = found,
        .elf_sha256 = sha256,
        .flashed_segments = filtered.count,
        .flashed_bytes = filtered.total_bytes,
        .skipped_option_segments = filtered.skipped_option_segments,
        .before = primary.before,
        .after = primary.after,
        .delta = delta,
    };
    if (req.failure) |fail_probe| {
        const fail_pair = try parseMem32Pair(result.output, fail_probe.addr);
        const fail_delta = deltaU32(fail_pair.before, fail_pair.after);
        out.failure_before = fail_pair.before;
        out.failure_after = fail_pair.after;
        out.failure_delta = fail_delta;
        if (fail_delta > fail_probe.max_advance) return error.FailureCounterAdvanced;
    }
    return out;
}

fn formatObserveCommands(req: Request, out: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    try writer.writeAll("r\ng\nsleep 300\nh\n");
    try writer.print("mem32 0x{X:0>8} 1\n", .{req.symbol_addr});
    if (req.failure) |f| try writer.print("mem32 0x{X:0>8} 1\n", .{f.addr});
    try writer.print("g\nsleep {d}\nh\nmem32 0x{X:0>8} 1\n", .{ req.seconds * 1000, req.symbol_addr });
    if (req.failure) |f| try writer.print("mem32 0x{X:0>8} 1\n", .{f.addr});
    try writer.writeAll("g\nexit\n");
    return writer.buffered();
}

fn stageBinCommands(
    io: std.Io,
    dir: std.Io.Dir,
    scratch: []const u8,
    usb: []const u8,
    id: u64,
    segments: []const elf_image.Segment,
    out: []u8,
) ![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    try writer.writeAll("h\n");
    for (segments, 0..) |seg, index| {
        var name_buf: [96]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "memprobe-{s}-{x}-s{d}.bin", .{ usb, id, index });
        const file = try dir.createFile(io, name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, seg.bytes);
        try writer.print(
            "loadbin \"{s}{c}{s}\", 0x{X:0>8}\nverifybin \"{s}{c}{s}\", 0x{X:0>8}\n",
            .{ scratch, std.fs.path.sep, name, seg.paddr, scratch, std.fs.path.sep, name, seg.paddr },
        );
    }
    try writer.writeAll("exit\n");
    return writer.buffered();
}

fn cleanBinStage(io: std.Io, dir: std.Io.Dir, usb: []const u8, id: u64, count: usize) void {
    var name_buf: [96]u8 = undefined;
    for (0..count) |index| {
        const name = std.fmt.bufPrint(&name_buf, "memprobe-{s}-{x}-s{d}.bin", .{ usb, id, index }) catch return;
        dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.print("memprobe cleanup ({s}): {s}\n", .{ name, @errorName(err) }),
        };
    }
}
