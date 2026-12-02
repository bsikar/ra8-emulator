const builtin = @import("builtin");
const std = @import("std");

const commander = @import("ra8").host.jlink.commander;
const elf_image = @import("ra8").host.jlink.elf_image;
const memprobe = @import("ra8").host.jlink.memprobe;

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
    const tool: commander.Tool = .{ .program = program, .scratch = scratch, .timeout_ms = 5_000 };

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
