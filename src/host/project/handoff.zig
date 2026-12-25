//! Receipt persistence and validation before handing immutable ELF bytes to an app.
const std = @import("std");

const arguments = @import("arguments.zig");
const config = @import("config.zig");
const files = @import("files.zig");
const Fixture = @import("test_fixture.zig").Fixture;
const paths = @import("../workspace/path.zig");
const Project = @import("project.zig").Project;
const receipt = @import("receipt.zig");
const source = @import("../build/source.zig");

pub fn save(project: *Project, name: []const u8, bytes: []const u8) !void {
    const workspace = project.workspace orelse return error.ProjectNotOpen;
    const root = workspace.dir;
    const parent = try paths.parent(root, project.base.io, name);
    defer parent.close(project.base.io);
    parent.dir.writeFile(
        project.base.io,
        .{ .sub_path = parent.name, .data = bytes, .flags = .{ .exclusive = true } },
    ) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        const prior = try files.read(project.allocator, project.base.io, root, name, 32_768);
        defer project.allocator.free(prior);
        if (!std.mem.eql(u8, prior, bytes)) return error.BuildReceiptConflict;
    };
}

pub fn verify(project: *Project, value: receipt.Receipt) ![]u8 {
    const parsed = project.parsed orelse return error.ProjectNotOpen;
    const workspace = project.workspace orelse return error.ProjectNotOpen;
    const runner = if (project.runner) |*r| r else return error.ProjectNotOpen;
    try project.checkConfig();
    if (!std.mem.eql(u8, value.config_sha256, &project.config_sha256) or
        !std.mem.eql(u8, value.target, parsed.value.target))
    {
        return error.ProjectConfigChanged;
    }

    // Bind the supplied receipt to the current configuration and selected build.
    const recipe = try config.findRecipe(parsed.value, value.recipe);
    try currentBuild(project, value);

    var name_buf: [1024]u8 = undefined;
    const original_path = try std.fmt.bufPrint(&name_buf, "{s}/result.json", .{value.directory});
    const bytes = try files.read(project.allocator, project.base.io, workspace.dir, original_path, 32_768);
    defer project.allocator.free(bytes);
    const original = try receipt.record(project.allocator, bytes);
    defer original.deinit();
    try receipt.validate(value, original.value);

    try arguments.verify(project.allocator, recipe, value, original.value, runner.compiler);

    // Bracket the ELF read with source hashes to catch edits during handoff.
    var cancel: std.atomic.Value(bool) = .init(false);
    const budget = project.budget(&cancel);
    const before = try source.revision(workspace.dir, budget);
    if (!std.mem.eql(u8, &before, value.source_sha256)) return error.SourceChanged;

    const elf = try files.read(
        project.allocator,
        project.base.io,
        workspace.dir,
        value.artifact,
        64 * 1024 * 1024,
    );
    errdefer project.allocator.free(elf);
    if (!std.mem.startsWith(u8, elf, "\x7fELF")) return error.NotElf;
    if (!std.mem.eql(u8, &files.digest(elf), value.artifact_sha256)) return error.ArtifactChanged;

    const after = try source.revision(workspace.dir, budget);
    if (!std.mem.eql(u8, &before, &after)) return error.SourceChanged;

    return elf;
}

fn currentBuild(project: *Project, value: receipt.Receipt) !void {
    if (project.latest_id != 0 and project.latest_id != value.build_id) return error.StaleBuildSelection;
    if (project.latest_id != 0) {
        const runner = if (project.runner) |*r| r else return error.ProjectNotOpen;
        const job = try runner.get(project.latest_id);
        if (!job.done.load(.acquire)) return error.BuildBusy;
        if (job.result_len > job.result.len) return error.InvalidBuildReceipt;
        const current = try receipt.record(project.allocator, job.result[0..job.result_len]);
        defer current.deinit();
        if (!std.mem.eql(u8, value.directory, current.value.directory)) return error.StaleBuildSelection;
    }
}

test "project handoff binds recipe options and original success state, rather than trusting receipt claims" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.receipt();
    const path = Fixture.directory ++ "/result.json";
    const bytes = try files.read(std.testing.allocator, std.testing.io, f.tmp.dir, path, 32_768);
    defer std.testing.allocator.free(bytes);
    var original = try receipt.record(std.testing.allocator, bytes);
    defer original.deinit();
    original.value.options = &.{"-Dchanged=true"};
    const changed = try std.json.Stringify.valueAlloc(std.testing.allocator, original.value, .{});
    defer std.testing.allocator.free(changed);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = changed });
    try std.testing.expectError(error.InvalidBuildReceipt, f.project.load(Fixture.receipt_path));
    original.value.state = "failed";
    const failed = try std.json.Stringify.valueAlloc(std.testing.allocator, original.value, .{});
    defer std.testing.allocator.free(failed);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = failed });
    try std.testing.expectError(error.BuildNotSuccessful, f.project.load(Fixture.receipt_path));
}

test "handoff save allows identical rewrites, rejects conflicts, and refuses closed projects" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(std.testing.io, "receipts");
    try save(&f.project, "receipts/a.json", "{\"ok\":1}");
    try save(&f.project, "receipts/a.json", "{\"ok\":1}");
    try std.testing.expectError(error.BuildReceiptConflict, save(&f.project, "receipts/a.json", "{\"ok\":2}"));
    f.project.close();
    try std.testing.expectError(error.ProjectNotOpen, save(&f.project, "receipts/b.json", "{}"));
}
