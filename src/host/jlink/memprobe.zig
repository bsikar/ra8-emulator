//! Physical flash/verify and bounded RAM symbol counter observation via
//! `ra8_probe` (default) or legacy SEGGER J-Link Commander. Validates every
//! `PT_LOAD` segment, skips explicitly listed option-setting regions,
//! programs & verifies flash-window segments, and checks counter advancement.
const builtin = @import("builtin");
const std = @import("std");

const commander = @import("commander.zig");
const elf_image = @import("elf_image.zig");
const emu_list = @import("emu_list.zig");
const identity = @import("identity.zig");
const ra8_probe = @import("ra8_probe.zig");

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

fn deltaU32(before: u32, after: u32) u32 {
    return after -% before;
}

fn filterFlashSegments(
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

fn parseMem32Pair(output: []const u8, addr: u32) !MemPair {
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

    if (tool.isRa8Probe()) {
        const res = try ra8_probe.runMemprobe(io, tool.execConfig(), .{
            .serial = req.serial,
            .device = req.device,
            .elf = req.elf,
            .symbol_name = req.symbol_name,
            .min_advance = req.min_advance,
            .seconds = req.seconds,
            .failure_name = if (req.failure) |f| f.name else null,
            .max_failure_advance = if (req.failure) |f| f.max_advance else 0,
        }, text);
        return .{
            .identity = found,
            .elf_sha256 = sha256,
            .flashed_segments = filtered.count,
            .flashed_bytes = filtered.total_bytes,
            .skipped_option_segments = filtered.skipped_option_segments,
            .before = res.before,
            .after = res.after,
            .delta = res.delta,
            .failure_before = res.failure_before,
            .failure_after = res.failure_after,
            .failure_delta = res.failure_delta,
        };
    }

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

const memprobe = @This();

test "filterFlashSegments skips allowed option regions and rejects outside segments" {
    const segs = [_]elf_image.Segment{
        .{ .paddr = 0x0200_0000, .bytes = "code" },
        .{ .paddr = 0x02C9_F040, .bytes = "ofs0" },
    };
    const opts = [_]memprobe.AddrRange{.{ .base = 0x02C9_F000, .size = 0x1000 }};
    var out: [elf_image.max_segments]elf_image.Segment = undefined;
    const res = try memprobe.filterFlashSegments(&segs, 0x0200_0000, 0x0010_0000, &opts, &out);
    try std.testing.expectEqual(@as(usize, 1), res.count);
    try std.testing.expectEqual(@as(usize, 4), res.total_bytes);
    try std.testing.expectEqual(@as(usize, 1), res.skipped_option_segments);

    const bad = [_]elf_image.Segment{
        .{ .paddr = 0x0200_0000, .bytes = "code" },
        .{ .paddr = 0x0300_0000, .bytes = "stray" },
    };
    try std.testing.expectError(
        error.AddressOutOfRange,
        memprobe.filterFlashSegments(&bad, 0x0200_0000, 0x0010_0000, &opts, &out),
    );
}

fn makeTwoSegArmElf(
    paddr0: u32,
    payload0: []const u8,
    paddr1: u32,
    payload1: []const u8,
    out: []u8,
) []const u8 {
    const ph_size = 32;
    const hdr_size = 52;
    const data_off0: usize = hdr_size + 2 * ph_size;
    const data_off1: usize = data_off0 + payload0.len;
    @memset(out[0..data_off0], 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    out[6] = 1;
    std.mem.writeInt(u16, out[16..18], 2, .little);
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], paddr0 | 1, .little);
    std.mem.writeInt(u32, out[28..32], hdr_size, .little);
    std.mem.writeInt(u16, out[40..42], hdr_size, .little);
    std.mem.writeInt(u16, out[42..44], ph_size, .little);
    std.mem.writeInt(u16, out[44..46], 2, .little);
    writePh(out[hdr_size..], data_off0, paddr0, payload0.len);
    writePh(out[hdr_size + ph_size ..], data_off1, paddr1, payload1.len);
    @memcpy(out[data_off0..][0..payload0.len], payload0);
    @memcpy(out[data_off1..][0..payload1.len], payload1);
    return out[0 .. data_off1 + payload1.len];
}

fn writePh(ph: []u8, offset: usize, paddr: u32, len: usize) void {
    std.mem.writeInt(u32, ph[0..4], 1, .little);
    std.mem.writeInt(u32, ph[4..8], @intCast(offset), .little);
    std.mem.writeInt(u32, ph[8..12], paddr, .little);
    std.mem.writeInt(u32, ph[12..16], paddr, .little);
    std.mem.writeInt(u32, ph[16..20], @intCast(len), .little);
    std.mem.writeInt(u32, ph[20..24], @intCast(len), .little);
}

fn writeFakeProbeTool(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    const io = std.testing.io;
    if (builtin.os.tag == .windows) {
        const script =
            "@echo off\r\n" ++
            "set \"dir=%~dp0\"\r\n" ++
            "echo S/N: 1086567198\r\n" ++
            "echo E000ED00 = 411FD231 \r\n" ++
            ":next\r\n" ++
            "if \"%~2\"==\"\" goto last\r\n" ++
            "shift\r\n" ++
            "goto next\r\n" ++
            ":last\r\n" ++
            "type \"%~1\" >>\"%dir%scripts.log\"\r\n" ++
            "findstr /c:\"verifybin\" \"%~1\" >nul && echo Verify successful.\r\n" ++
            "findstr /c:\"mem32\" \"%~1\" >nul && (\r\n" ++
            "  if exist \"%dir%low_progress\" (\r\n" ++
            "    echo 22000010 = 00000002\r\n" ++
            "    echo 22000010 = 00000004\r\n" ++
            "  ) else (\r\n" ++
            "    echo 22000010 = FFFFFFFE\r\n" ++
            "    echo 22000014 = 00000000\r\n" ++
            "    echo 22000010 = 00000003\r\n" ++
            "    if exist \"%dir%fail_tick\" (echo 22000014 = 00000001) else (echo 22000014 = 00000000)\r\n" ++
            "  )\r\n" ++
            ")\r\n" ++
            "exit /b 0\r\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "fake_memprobe.cmd", .data = script });
        return tmp.dir.realPathFileAlloc(io, "fake_memprobe.cmd", alloc);
    }
    const script =
        "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\n" ++
        "printf 'S/N: 1086567198\\nE000ED00 = 411FD231 \\n'\n" ++
        "eval \"last=\\${$#}\"\n" ++
        "cat \"$last\" >> \"$dir/scripts.log\"\n" ++
        "if grep -q 'verifybin' \"$last\"; then\n" ++
        "  printf 'Verify successful.\\n'\n" ++
        "fi\n" ++
        "if grep -q 'mem32' \"$last\"; then\n" ++
        "  if [ -f \"$dir/low_progress\" ]; then\n" ++
        "    printf '22000010 = 00000002\\n22000010 = 00000004\\n'\n" ++
        "  else\n" ++
        "    printf '22000010 = FFFFFFFE\\n22000014 = 00000000\\n22000010 = 00000003\\n'\n" ++
        "    if [ -f \"$dir/fail_tick\" ]; then\n" ++
        "      printf '22000014 = 00000001\\n'\n" ++
        "    else\n" ++
        "      printf '22000014 = 00000000\\n'\n" ++
        "    fi\n" ++
        "  fi\n" ++
        "fi\n";
    const file = try tmp.dir.createFile(io, "fake_memprobe.sh", .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);
    return tmp.dir.realPathFileAlloc(io, "fake_memprobe.sh", alloc);
}

test "parseMem32Pair and deltaU32 handle u32 wraparound" {
    const pair = try memprobe.parseMem32Pair(
        "J-Link>mem32 0x22000010 1\n22000010 = FFFFFFFE\n22000010 = 00000003\n",
        0x2200_0010,
    );
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFE), pair.before);
    try std.testing.expectEqual(@as(u32, 0x0000_0003), pair.after);
    try std.testing.expectEqual(@as(u32, 5), memprobe.deltaU32(pair.before, pair.after));
}

test "memprobe run flashes via loadbin, skips option segments, checks delta and failure counter" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const program = try writeFakeProbeTool(&tmp, alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{
        .program = program,
        .scratch = scratch,
        .timeout_ms = 5_000,
        .backend = .jlink,
    };

    var elf_buf: [512]u8 = undefined;
    const elf = makeTwoSegArmElf(0x0200_0000, "flash-code", 0x02C9_F040, "option-bytes", &elf_buf);
    const opts = [_]memprobe.AddrRange{.{ .base = 0x02C9_F000, .size = 0x1000 }};
    var text: [16384]u8 = undefined;

    const req: memprobe.Request = .{
        .serial = 1086567198,
        .device = "R7KA8D2KF_CPU0",
        .cpuid = 0x411F_D231,
        .flash_base = 0x0200_0000,
        .flash_size = 0x0010_0000,
        .option_regions = &opts,
        .elf = elf,
        .symbol_name = "g_blink_tick",
        .symbol_addr = 0x2200_0010,
        .min_advance = 5,
        .seconds = 1,
        .failure = .{ .name = "g_fail", .addr = 0x2200_0014, .max_advance = 0 },
    };

    const ok = try memprobe.run(io, tool, req, &text);
    try std.testing.expectEqual(@as(usize, 1), ok.flashed_segments);
    try std.testing.expectEqual(@as(usize, 1), ok.skipped_option_segments);
    try std.testing.expectEqual(@as(u32, 5), ok.delta);
    try std.testing.expectEqual(@as(?u32, 0), ok.failure_delta);

    const scripts = try tmp.dir.readFileAlloc(io, "scripts.log", alloc, .limited(8192));
    defer alloc.free(scripts);
    try std.testing.expect(std.mem.indexOf(u8, scripts, "loadbin \"") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripts, "verifybin \"") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripts, "02C9F040") == null);

    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "memprobe-"));
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "fail_tick", .data = "1" });
    try std.testing.expectError(error.FailureCounterAdvanced, memprobe.run(io, tool, req, &text));

    try tmp.dir.writeFile(io, .{ .sub_path = "low_progress", .data = "1" });
    try std.testing.expectError(error.ProgressTooSmall, memprobe.run(io, tool, req, &text));
}

fn writeFakeRa8Memprobe(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    const io = std.testing.io;
    if (builtin.os.tag == .windows) {
        const script =
            "@echo off\r\n" ++
            "set \"dir=%~dp0\"\r\n" ++
            "if \"%~1\"==\"info\" (\r\n" ++
            "  echo {\"status\":\"PASS\",\"cpuid\":1092604465}\r\n" ++
            "  exit /b 0\r\n" ++
            ")\r\n" ++
            "if exist \"%dir%low_progress\" (\r\n" ++
            "  echo memprobe: counter delta 2 ^< min_advance 5>&2\r\n" ++
            "  exit /b 1\r\n" ++
            ")\r\n" ++
            "if exist \"%dir%fail_tick\" (\r\n" ++
            "  echo memprobe: failure counter delta 1 ^> max 0>&2\r\n" ++
            "  exit /b 1\r\n" ++
            ")\r\n" ++
            "echo {\"status\":\"PASS\",\"board\":\"ek-ra8d2\",\"serial\":1086567198,\"cpuid\":1092604465,\"before\":4294967294,\"after\":3,\"delta\":5,\"flashed_segments\":1,\"skipped_option_segments\":1,\"failure_before\":0,\"failure_after\":0,\"failure_delta\":0}\r\n" ++
            "exit /b 0\r\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "fake_ra8_probe_mp.cmd", .data = script });
        return tmp.dir.realPathFileAlloc(io, "fake_ra8_probe_mp.cmd", alloc);
    }
    const script =
        "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\n" ++
        "if [ \"$1\" = \"info\" ]; then\n" ++
        "  printf '{\"status\":\"PASS\",\"cpuid\":1092604465}\\n'\n" ++
        "  exit 0\n" ++
        "fi\n" ++
        "if [ -f \"$dir/low_progress\" ]; then\n" ++
        "  printf 'memprobe: counter delta 2 < min_advance 5\\n' >&2\n" ++
        "  exit 1\n" ++
        "fi\n" ++
        "if [ -f \"$dir/fail_tick\" ]; then\n" ++
        "  printf 'memprobe: failure counter delta 1 > max 0\\n' >&2\n" ++
        "  exit 1\n" ++
        "fi\n" ++
        "printf '{\"status\":\"PASS\",\"board\":\"ek-ra8d2\",\"serial\":1086567198,\"cpuid\":1092604465,\"before\":4294967294,\"after\":3,\"delta\":5,\"flashed_segments\":1,\"skipped_option_segments\":1,\"failure_before\":0,\"failure_after\":0,\"failure_delta\":0}\\n'\n";
    const file = try tmp.dir.createFile(io, "fake_ra8_probe_mp.sh", .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writeStreamingAll(io, script);
    return tmp.dir.realPathFileAlloc(io, "fake_ra8_probe_mp.sh", alloc);
}

test "memprobe run defaults to ra8_probe backend, parses JSON receipt, and cleans scratch" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const program = try writeFakeRa8Memprobe(&tmp, alloc);
    defer alloc.free(program);
    const scratch = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(scratch);
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };
    try std.testing.expect(tool.isRa8Probe());

    var elf_buf: [512]u8 = undefined;
    const elf = makeTwoSegArmElf(0x0200_0000, "flash-code", 0x02C9_F040, "option-bytes", &elf_buf);
    const opts = [_]memprobe.AddrRange{.{ .base = 0x02C9_F000, .size = 0x1000 }};
    var text: [16384]u8 = undefined;

    const req: memprobe.Request = .{
        .serial = 1086567198,
        .device = "R7KA8D2KF_CPU0",
        .cpuid = 0x411F_D231,
        .flash_base = 0x0200_0000,
        .flash_size = 0x0010_0000,
        .option_regions = &opts,
        .elf = elf,
        .symbol_name = "g_blink_tick",
        .symbol_addr = 0x2200_0010,
        .min_advance = 5,
        .seconds = 1,
        .failure = .{ .name = "g_fail", .addr = 0x2200_0014, .max_advance = 0 },
    };

    const ok = try memprobe.run(io, tool, req, &text);
    try std.testing.expectEqual(@as(usize, 1), ok.flashed_segments);
    try std.testing.expectEqual(@as(usize, 1), ok.skipped_option_segments);
    try std.testing.expectEqual(@as(u32, 5), ok.delta);
    try std.testing.expectEqual(@as(?u32, 0), ok.failure_delta);

    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "memprobe-"));
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "fail_tick", .data = "1" });
    try std.testing.expectError(error.FailureCounterAdvanced, memprobe.run(io, tool, req, &text));

    try tmp.dir.writeFile(io, .{ .sub_path = "low_progress", .data = "1" });
    try std.testing.expectError(error.ProgressTooSmall, memprobe.run(io, tool, req, &text));
}
