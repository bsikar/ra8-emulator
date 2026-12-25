//! End-to-end host tests running real SDHI firmware against FAT images passed
//! through `--sd-image` (read-only overlay and `--sd-writable`) and `--sd-dir`.
const std = @import("std");
const ra8 = @import("ra8");
const test_paths = @import("test_paths");

const io = std.testing.io;
const gpa = std.testing.allocator;
const disk_file = ra8.host.disk_file;
const Folder = ra8.host.folder.Folder;
const mkimage = ra8.components.sd_card.mkimage;
const sd_image = ra8.components.sd_card.image;

const firmware_elf = "tests/fixtures/sdhi/ra8_io_sdhi_demo.elf";
const pass_banner = "ra8_io_sdhi_demo: sd:/LOGS/A.TXT 512 bytes PASS";
const budget = "50000000";

const FileDigest = struct {
    size: u64,
    sha256: [32]u8,
};

const RunResult = struct {
    stdout: []u8,
    report: std.json.Parsed(std.json.Value),

    fn deinit(self: *RunResult) void {
        self.report.deinit();
        gpa.free(self.stdout);
    }
};

fn populateFixtureDir(dir: std.Io.Dir) !void {
    try dir.createDirPath(io, "DOCS");
    try dir.writeFile(io, .{ .sub_path = "HELLO.TXT", .data = "hello sdhi world\n" });
    try dir.writeFile(io, .{ .sub_path = "NOTES.TXT", .data = "short note" });
    try dir.writeFile(io, .{ .sub_path = "README.TXT", .data = "sdhi fat fixture\n" });
    try dir.writeFile(io, .{ .sub_path = "DOCS/INFO.TXT", .data = "nested file" });
}

fn buildFatImage(src: std.Io.Dir, out: std.Io.Dir, name: []const u8) ![:0]u8 {
    var img = sd_image.Image.init(gpa);
    defer img.deinit();
    _ = try mkimage.build(gpa, &img, Folder.of(io, src), "SDHI");
    try disk_file.replace(io, out, name, &img);
    return out.realPathFileAlloc(io, name, gpa);
}

fn digestFile(dir: std.Io.Dir, name: []const u8) !FileDigest {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const count = try file.readPositionalAll(io, &buf, offset);
        if (count == 0) break;
        hash.update(buf[0..count]);
        offset += count;
    }
    return .{ .size = offset, .sha256 = hash.finalResult() };
}

fn parseReport(stdout: []const u8) !std.json.Parsed(std.json.Value) {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    var found: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "{\"schema\":")) continue;
        if (found != null) return error.DuplicateReport;
        found = line;
    }
    const json_line = found orelse return error.MissingReport;
    return std.json.parseFromSlice(std.json.Value, gpa, json_line, .{ .allocate = .alloc_always });
}

fn runSdhiDemo(extra: []const []const u8) !RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        test_paths.emulator,
        firmware_elf,
        "--console",
        "--until",
        pass_banner,
        "--instructions",
        budget,
        "--report",
        "json",
    });
    try argv.appendSlice(gpa, extra);

    const result = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    defer gpa.free(result.stderr);
    errdefer gpa.free(result.stdout);

    if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("sdhi demo failed ({any})\nstdout:\n{s}\nstderr:\n{s}\n", .{
            result.term,
            result.stdout,
            result.stderr,
        });
        return error.EmulatorFailed;
    }
    const report = try parseReport(result.stdout);
    return .{ .stdout = result.stdout, .report = report };
}

fn hasConsoleLine(stdout: []const u8, expected: []const u8) bool {
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "console> ")) continue;
        if (std.mem.eql(u8, line["console> ".len..], expected)) return true;
    }
    return false;
}

fn expectConsoleLine(stdout: []const u8, expected: []const u8) !void {
    if (!hasConsoleLine(stdout, expected)) {
        std.debug.print("missing console line: {s}\nfull stdout:\n{s}\n", .{ expected, stdout });
        return error.MissingConsoleLine;
    }
}

fn expectSdhiActivity(doc: std.json.Value) !void {
    const storage = doc.object.get("storage").?;
    const sdhi = storage.object.get("sdhi").?;
    const sd_spi = storage.object.get("sd_spi").?;
    try std.testing.expect(sdhi.object.get("reads").?.integer > 0);
    try std.testing.expect(sdhi.object.get("writes").?.integer > 0);
    try std.testing.expectEqual(@as(i64, 0), sd_spi.object.get("reads").?.integer);
    try std.testing.expectEqual(@as(i64, 0), sd_spi.object.get("writes").?.integer);

    const console = doc.object.get("serial").?.object.get("console").?;
    try std.testing.expectEqualStrings(pass_banner, console.object.get("last").?.string);
}

fn expectFixtureListing(stdout: []const u8) !void {
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: boot");
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: card ready");
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: entry DOCS 0 bytes");
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: entry HELLO.TXT 17 bytes");
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: entry NOTES.TXT 10 bytes");
    try expectConsoleLine(stdout, "ra8_io_sdhi_demo: entry README.TXT 17 bytes");
    try expectConsoleLine(stdout, pass_banner);
    try std.testing.expect(std.mem.indexOf(u8, stdout, "ra8_io_sdhi_demo: FAIL") == null);
}

test "firmware mounts a FAT --sd-image over SDHI, lists root files, and leaves host image untouched" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "card_src");
    var src = try tmp.dir.openDir(io, "card_src", .{ .iterate = true });
    defer src.close(io);
    try populateFixtureDir(src);

    const img_path = try buildFatImage(src, tmp.dir, "fat.img");
    defer gpa.free(img_path);
    const before = try digestFile(tmp.dir, "fat.img");

    var run = try runSdhiDemo(&.{ "--sd-image", img_path });
    defer run.deinit();

    try expectFixtureListing(run.stdout);
    try std.testing.expect(!hasConsoleLine(run.stdout, "ra8_io_sdhi_demo: entry LOGS 0 bytes"));
    try expectSdhiActivity(run.report.value);

    const after = try digestFile(tmp.dir, "fat.img");
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expectEqualSlices(u8, &before.sha256, &after.sha256);
}

test "firmware with --sd-image --sd-writable persists newly created LOGS directory to host image" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "card_src");
    var src = try tmp.dir.openDir(io, "card_src", .{ .iterate = true });
    defer src.close(io);
    try populateFixtureDir(src);

    const img_path = try buildFatImage(src, tmp.dir, "writable.img");
    defer gpa.free(img_path);
    const before = try digestFile(tmp.dir, "writable.img");

    var first = try runSdhiDemo(&.{ "--sd-image", img_path, "--sd-writable" });
    defer first.deinit();
    try expectFixtureListing(first.stdout);
    try expectSdhiActivity(first.report.value);

    const after = try digestFile(tmp.dir, "writable.img");
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expect(!std.mem.eql(u8, &before.sha256, &after.sha256));

    var second = try runSdhiDemo(&.{ "--sd-image", img_path });
    defer second.deinit();
    try expectFixtureListing(second.stdout);
    try expectConsoleLine(second.stdout, "ra8_io_sdhi_demo: entry LOGS 0 bytes");
    try expectSdhiActivity(second.report.value);
}

test "firmware mounts a FAT volume built from --sd-dir over SDHI and lists every root entry" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "folder");
    var folder = try tmp.dir.openDir(io, "folder", .{ .iterate = true });
    defer folder.close(io);
    try populateFixtureDir(folder);

    const folder_path = try tmp.dir.realPathFileAlloc(io, "folder", gpa);
    defer gpa.free(folder_path);

    var run = try runSdhiDemo(&.{ "--sd-dir", folder_path });
    defer run.deinit();

    try expectFixtureListing(run.stdout);
    try std.testing.expect(!hasConsoleLine(run.stdout, "ra8_io_sdhi_demo: entry LOGS 0 bytes"));
    try expectSdhiActivity(run.report.value);
}
