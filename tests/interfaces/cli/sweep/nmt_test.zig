//! Covers src/interfaces/cli/sweep/nmt.zig and `--nmt` parsing in cli.zig.
const std = @import("std");

const cli_app = @import("cli_app");
const ra8 = @import("ra8");

const sweep_cli = cli_app.sweep.cli;
const sweep_nmt = cli_app.sweep.nmt;
const matrix = ra8.board.sizing.matrix;

test "sweep --nmt defaults to ra8p1 with all 16 batch x placement x compute scenarios" {
    const options = try sweep_cli.parse(&[_][]const u8{"--nmt"});
    const job = options.nmt.?;
    try std.testing.expectEqualStrings("ra8p1", job.part);
    try std.testing.expectEqual(@as(usize, 16), job.scenarioCount());
    try std.testing.expect(!options.json);
    try std.testing.expect(!job.all_configs);
}

test "sweep --nmt parses explicit filters and rejects invalid combinations" {
    const options = try sweep_cli.parse(&[_][]const u8{
        "--nmt",       "--part",   "ra8p1",     "--batch",     "32",
        "--placement", "sdram",    "--compute", "u55",         "--shortlist",
        "0",           "--config", "all",       "--target-ms", "150",
        "--report",    "json",
    });
    const job = options.nmt.?;
    try std.testing.expectEqual(@as(usize, 1), job.scenarioCount());
    try std.testing.expectEqual(@as(u32, 0), job.shortlist_per_bubble);
    try std.testing.expect(job.all_configs);
    try std.testing.expect(options.json);
    try std.testing.expectEqual(@as(?u64, 150_000_000), options.target_ns);

    // ra8d2 lacks Ethos-U55 so --compute both or u55 is refused, while m85 is accepted.
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8d2" }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8d2", "--compute", "u55" }));
    const d2 = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8d2", "--compute", "m85" });
    try std.testing.expectEqualStrings("ra8d2", d2.nmt.?.part);

    // Mixing --nmt with --elf or synthetic flags is refused.
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--weights-mib", "8" }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--elf", "a.elf", "--ms", "1" }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--batch", "0" }));
}

test "sweep --nmt JSON output parses cleanly for all 16 scenarios and all 144 configs" {
    const options = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8p1", "--report", "json" });
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try sweep_nmt.emit(&buffer.writer, options.nmt.?, options.target_ns, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buffer.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("nmt_decode_sizing", root.get("report").?.string);
    try std.testing.expectEqualStrings("ra8p1", root.get("part").?.string);
    try std.testing.expectEqual(@as(usize, 16), root.get("scenarios").?.array.items.len);

    // Also verify --config all emits all 144 memory configs per scenario.
    const single = try sweep_cli.parse(&[_][]const u8{
        "--nmt", "--batch", "32", "--placement", "sdram", "--compute", "u55", "--config", "all", "--report", "json",
    });
    var full_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer full_buf.deinit();
    try sweep_nmt.emit(&full_buf.writer, single.nmt.?, single.target_ns, true);
    const full_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full_buf.written(), .{});
    defer full_parsed.deinit();
    const scenario = full_parsed.value.object.get("scenarios").?.array.items[0].object;
    try std.testing.expectEqual(@as(usize, matrix.count), scenario.get("configs").?.array.items.len);
}

test "sweep --nmt table output lists all 16 scenarios with header and caveat" {
    const options = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8p1" });
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try sweep_nmt.emit(&buffer.writer, options.nmt.?, options.target_ns, false);
    const text = buffer.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "nmt decode sizing sweep: part ra8p1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "16 scenario(s) x 144 configs") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "   64  sdram  u55 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "note: sizes and byte counts are exact") != null);
}
