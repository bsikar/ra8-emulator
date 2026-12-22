//! `ra8_emulator cluster`: two real boards on one lock-step timeline.
const std = @import("std");

const cli = @import("cli_app");

const elf = @import("test_paths").call_tree;
const cluster = cli.cluster;

test "cluster steps two booted boards through every quantum of the requested duration" {
    const cfg = try cluster.config.parse(&.{
        "--node",        "a=" ++ elf,
        "--node",        "b=" ++ elf,
        "--link",        "uart:a:b:921600",
        "--duration-ms", "1",
        "--quantum-us",  "20",
    });
    const summary = try cluster.runner.execute(std.testing.allocator, std.testing.io, &cfg);
    try std.testing.expectEqual(@as(usize, 2), summary.nodes_booted);
    try std.testing.expectEqual(@as(u64, 50), summary.quanta_executed);
    try std.testing.expectEqual(@as(u64, 1_000_000), summary.final_ns);
}

test "cluster refuses a uart link that names an unknown or repeated node before booting" {
    const unknown = try cluster.config.parse(&.{
        "--node", "a=nonexistent-a.elf",
        "--node", "b=nonexistent-b.elf",
        "--link", "uart:a:ghost",
    });
    try std.testing.expectError(
        error.UnknownLinkNode,
        cluster.runner.execute(std.testing.allocator, std.testing.io, &unknown),
    );
    const same = try cluster.config.parse(&.{
        "--node", "a=nonexistent-a.elf",
        "--node", "b=nonexistent-b.elf",
        "--link", "uart:a:a",
    });
    try std.testing.expectError(
        error.InvalidLinkSpec,
        cluster.runner.execute(std.testing.allocator, std.testing.io, &same),
    );
}

test "cluster writes the requested waveform capture for a uart link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const vcd = try std.fs.path.join(std.testing.allocator, &.{ root, "lab.vcd" });
    defer std.testing.allocator.free(vcd);
    const cfg = try cluster.config.parse(&.{
        "--node",        "a=" ++ elf,
        "--node",        "b=" ++ elf,
        "--link",        "uart:a:b",
        "--vcd",         vcd,
        "--duration-ms", "1",
    });
    _ = try cluster.runner.execute(std.testing.allocator, std.testing.io, &cfg);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, vcd, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "a_tx") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "b_tx") != null);
}
