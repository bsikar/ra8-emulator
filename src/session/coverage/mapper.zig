//! Maps CPU structural coverage snapshots onto source files, lines, and functions.
//!
//! Uses DWARF `.debug_line`, `.debug_info`, and ELF `.symtab` purely over
//! in-memory slices (ADR 0004 D20: zero host filesystem I/O).
const std = @import("std");

const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const dwarf_info = @import("../dwarf/info.zig");
const dwarf_line = @import("../dwarf/line/line.zig");
const dwarf_line_find = @import("../dwarf/line/find.zig");
const elf = @import("ra8_board").image.elf;
const symbols = @import("../symbols.zig");

pub const LineCoverage = struct { line: u32, hits: u64 };
pub const BranchCoverage = struct { line: u32, pc: u32, block_id: u32, taken: u64, not_taken: u64 };
pub const FunctionCoverage = struct { name: []u8, start_line: u32, start_pc: u32, hits: u64 };

pub const FileCoverage = struct {
    path: []u8,
    functions: []FunctionCoverage,
    lines: []LineCoverage,
    branches: []BranchCoverage,
    lines_found: u32,
    lines_hit: u32,
    functions_found: u32,
    functions_hit: u32,
    branches_found: u32,
    branches_hit: u32,

    pub fn deinit(self: *FileCoverage, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        for (self.functions) |e| {
            alloc.free(e.name);
        }
        alloc.free(self.functions);
        alloc.free(self.lines);
        alloc.free(self.branches);
    }
};

pub const Totals = struct {
    files: u32 = 0,
    functions_found: u32 = 0,
    functions_hit: u32 = 0,
    lines_found: u32 = 0,
    lines_hit: u32 = 0,
    branches_found: u32 = 0,
    branches_hit: u32 = 0,
    mcdc_decisions_total: u32 = 0,
    mcdc_decisions_covered: u32 = 0,
    mcdc_conditions_total: u32 = 0,
    mcdc_conditions_covered: u32 = 0,
};

pub const MappedReport = struct {
    files: []FileCoverage,
    totals: Totals = .{},
    unmapped_blocks: u64 = 0,
    unmapped_branches: u64 = 0,

    pub fn deinit(self: *MappedReport, allocator: std.mem.Allocator) void {
        for (self.files) |*entry| {
            entry.deinit(allocator);
        }
        allocator.free(self.files);
    }
};

pub const Location = struct {
    path: []const u8,
    line: u32,
    function_name: ?[]const u8 = null,
    function_start_line: u32 = 0,
    function_start_pc: u32 = 0,
};

pub const Resolver = struct {
    context: *anyopaque,
    resolveFn: *const fn (context: *anyopaque, pc: u32, path_buf: []u8) ?Location,

    pub fn resolve(self: Resolver, pc: u32, path_buf: []u8) ?Location {
        return self.resolveFn(self.context, pc, path_buf);
    }
};

pub fn build(
    allocator: std.mem.Allocator,
    image: ?elf.Image,
    snap: cpu_coverage.recorder.Snapshot,
    mcdc_summary: ?cpu_coverage.mcdc.Summary,
) !MappedReport {
    if (image) |loaded| {
        var ctx = ElfContext.init(loaded);
        return buildWithResolver(allocator, ctx.resolver(), snap, mcdc_summary);
    }
    var dummy: u8 = 0;
    return buildWithResolver(allocator, .{ .context = &dummy, .resolveFn = resolveNone }, snap, mcdc_summary);
}

pub fn buildWithResolver(
    allocator: std.mem.Allocator,
    resolver: Resolver,
    snap: cpu_coverage.recorder.Snapshot,
    mcdc_summary: ?cpu_coverage.mcdc.Summary,
) !MappedReport {
    var builders: std.ArrayList(FileBuilder) = .empty;
    errdefer deinitBuilders(allocator, &builders);

    var unmapped_blocks: u64 = 0;
    var unmapped_branches: u64 = 0;
    var path_buf: [dwarf_line.path.max_bytes]u8 = undefined;

    for (snap.blocks) |block| {
        const loc = resolver.resolve(block.pc, &path_buf) orelse {
            unmapped_blocks +|= block.count;
            continue;
        };
        const fb = try findOrAddFile(allocator, &builders, loc.path);
        try fb.addLineHit(allocator, loc.line, block.count);
        if (loc.function_name) |fn_name| {
            const start_line = if (loc.function_start_line != 0) loc.function_start_line else loc.line;
            try fb.addFunctionHit(allocator, fn_name, start_line, loc.function_start_pc, block.count);
        }
    }

    for (snap.branches) |branch| {
        const loc = resolver.resolve(branch.pc, &path_buf) orelse {
            unmapped_branches +|= 1;
            continue;
        };
        const fb = try findOrAddFile(allocator, &builders, loc.path);
        try fb.addBranchHit(allocator, loc.line, branch);
    }

    return finalizeBuilders(allocator, &builders, mcdc_summary, unmapped_blocks, unmapped_branches);
}

pub fn percentHundredths(hit: u32, found: u32) u32 {
    if (found == 0) return 0;
    const scaled: u64 = (@as(u64, hit) * 10_000 + (@as(u64, found) / 2)) / @as(u64, found);
    return @intCast(@min(scaled, 10_000));
}

fn finalizeBuilders(
    allocator: std.mem.Allocator,
    builders: *std.ArrayList(FileBuilder),
    mcdc_summary: ?cpu_coverage.mcdc.Summary,
    unmapped_blocks: u64,
    unmapped_branches: u64,
) !MappedReport {
    const files = try allocator.alloc(FileCoverage, builders.items.len);
    var built: usize = 0;
    errdefer freeFiles(allocator, files, built);
    for (builders.items) |*item| {
        files[built] = try item.finish(allocator);
        built += 1;
    }
    builders.deinit(allocator);
    std.mem.sort(FileCoverage, files, {}, order.file);
    return .{
        .files = files,
        .totals = computeTotals(files, mcdc_summary),
        .unmapped_blocks = unmapped_blocks,
        .unmapped_branches = unmapped_branches,
    };
}

fn resolveNone(_: *anyopaque, _: u32, _: []u8) ?Location {
    return null;
}

const ElfContext = struct {
    image: elf.Image,
    line_sections: dwarf_line.Sections,
    info_sections: dwarf_info.Sections,

    fn init(image: elf.Image) ElfContext {
        return .{
            .image = image,
            .line_sections = dwarf_line.ofImage(image),
            .info_sections = dwarf_info.ofImage(image),
        };
    }
    fn resolver(self: *ElfContext) Resolver {
        return .{ .context = self, .resolveFn = resolvePc };
    }

    fn resolvePc(ctx_ptr: *anyopaque, pc: u32, path_buf: []u8) ?Location {
        const self: *ElfContext = @ptrCast(@alignCast(ctx_ptr));
        const place = (dwarf_line.lookup(self.line_sections, pc) catch null) orelse return null;
        var writer: std.Io.Writer = .fixed(path_buf);
        formatPlacePath(&writer, place.file) catch return null;
        const path = writer.buffered();
        if (path.len == 0) return null;

        const fn_info = dwarf_info.containing(self.info_sections, pc) catch null;
        const sym_inside = symbols.inside(self.image, pc);
        const start_pc = if (fn_info) |f| f.low else if (sym_inside) |s| pc -% s.offset else pc;
        const start_line = if (fn_info) |f| f.decl_line else place.line;
        return .{
            .path = path,
            .line = place.line,
            .function_name = if (sym_inside) |s| s.name else null,
            .function_start_line = start_line,
            .function_start_pc = start_pc,
        };
    }
};

fn freeFiles(alloc: std.mem.Allocator, files: []FileCoverage, n: usize) void {
    for (files[0..n]) |*e| {
        e.deinit(alloc);
    }
    alloc.free(files);
}

fn deinitBuilders(alloc: std.mem.Allocator, list: *std.ArrayList(FileBuilder)) void {
    for (list.items) |*item| {
        item.deinit(alloc);
    }
    list.deinit(alloc);
}

fn formatPlacePath(out: *std.Io.Writer, file: dwarf_line.File) !void {
    if (file.compilation_directory.len != 0) return dwarf_line.path.write(out, file);
    if (file.directory.len != 0 and !dwarf_line_find.absolute(file.name)) {
        try out.writeAll(file.directory);
        try out.writeByte('/');
    }
    try out.writeAll(file.name);
}

const FileBuilder = struct {
    path: []u8,
    functions: std.ArrayList(FunctionCoverage) = .empty,
    lines: std.ArrayList(LineCoverage) = .empty,
    branches: std.ArrayList(BranchCoverage) = .empty,

    fn deinit(self: *FileBuilder, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        for (self.functions.items) |e| {
            alloc.free(e.name);
        }
        self.functions.deinit(alloc);
        self.lines.deinit(alloc);
        self.branches.deinit(alloc);
    }

    fn addLineHit(self: *FileBuilder, allocator: std.mem.Allocator, line: u32, count: u64) !void {
        for (self.lines.items) |*entry| {
            if (entry.line == line) {
                entry.hits +|= count;
                return;
            }
        }
        try self.lines.append(allocator, .{ .line = line, .hits = count });
    }

    fn addFunctionHit(
        self: *FileBuilder,
        allocator: std.mem.Allocator,
        name: []const u8,
        start_line: u32,
        start_pc: u32,
        count: u64,
    ) !void {
        for (self.functions.items) |*entry| {
            if (entry.start_pc == start_pc and std.mem.eql(u8, entry.name, name)) {
                entry.hits +|= count;
                if (start_line != 0 and (entry.start_line == 0 or start_line < entry.start_line)) {
                    entry.start_line = start_line;
                }
                return;
            }
        }
        const dup = try allocator.dupe(u8, name);
        errdefer allocator.free(dup);
        const item: FunctionCoverage = .{ .name = dup, .start_line = start_line, .start_pc = start_pc, .hits = count };
        try self.functions.append(allocator, item);
    }

    fn addBranchHit(
        self: *FileBuilder,
        allocator: std.mem.Allocator,
        line: u32,
        branch: cpu_coverage.recorder.BranchHit,
    ) !void {
        for (self.branches.items) |*entry| {
            if (entry.pc == branch.pc) {
                entry.taken +|= branch.taken;
                entry.not_taken +|= branch.not_taken;
                return;
            }
        }
        const item: BranchCoverage = .{
            .line = line,
            .pc = branch.pc,
            .block_id = @intCast(self.branches.items.len),
            .taken = branch.taken,
            .not_taken = branch.not_taken,
        };
        try self.branches.append(allocator, item);
    }

    fn finish(self: *FileBuilder, allocator: std.mem.Allocator) !FileCoverage {
        const lines = try self.lines.toOwnedSlice(allocator);
        errdefer allocator.free(lines);
        const functions = try self.functions.toOwnedSlice(allocator);
        errdefer allocator.free(functions);
        const branches = try self.branches.toOwnedSlice(allocator);
        errdefer allocator.free(branches);
        std.mem.sort(LineCoverage, lines, {}, order.line);
        std.mem.sort(FunctionCoverage, functions, {}, order.function);
        std.mem.sort(BranchCoverage, branches, {}, order.branch);
        const path = self.path;
        self.path = &.{};
        return buildFileSummary(path, functions, lines, branches);
    }
};

fn buildFileSummary(
    path: []u8,
    functions: []FunctionCoverage,
    lines: []LineCoverage,
    branches: []BranchCoverage,
) FileCoverage {
    var lines_hit: u32 = 0;
    for (lines) |entry| {
        if (entry.hits > 0) lines_hit += 1;
    }
    var functions_hit: u32 = 0;
    for (functions) |entry| {
        if (entry.hits > 0) functions_hit += 1;
    }
    var branches_hit: u32 = 0;
    for (branches, 0..) |*entry, idx| {
        entry.block_id = @intCast(idx);
        if (entry.taken > 0) branches_hit += 1;
        if (entry.not_taken > 0) branches_hit += 1;
    }
    return .{
        .path = path,
        .functions = functions,
        .lines = lines,
        .branches = branches,
        .lines_found = @intCast(lines.len),
        .lines_hit = lines_hit,
        .functions_found = @intCast(functions.len),
        .functions_hit = functions_hit,
        .branches_found = @intCast(branches.len * 2),
        .branches_hit = branches_hit,
    };
}

fn findOrAddFile(allocator: std.mem.Allocator, builders: *std.ArrayList(FileBuilder), path: []const u8) !*FileBuilder {
    for (builders.items) |*item| {
        if (std.mem.eql(u8, item.path, path)) return item;
    }
    const dup = try allocator.dupe(u8, path);
    errdefer allocator.free(dup);
    try builders.append(allocator, .{ .path = dup });
    return &builders.items[builders.items.len - 1];
}

fn computeTotals(files: []const FileCoverage, mcdc_summary: ?cpu_coverage.mcdc.Summary) Totals {
    var totals: Totals = .{ .files = @intCast(files.len) };
    for (files) |entry| {
        totals.functions_found += entry.functions_found;
        totals.functions_hit += entry.functions_hit;
        totals.lines_found += entry.lines_found;
        totals.lines_hit += entry.lines_hit;
        totals.branches_found += entry.branches_found;
        totals.branches_hit += entry.branches_hit;
    }
    if (mcdc_summary) |mcdc| {
        totals.mcdc_decisions_total = mcdc.decisions_total;
        totals.mcdc_decisions_covered = mcdc.decisions_covered;
        totals.mcdc_conditions_total = mcdc.conditions_total;
        totals.mcdc_conditions_covered = mcdc.conditions_covered;
    }
    return totals;
}

const order = struct {
    fn file(_: void, a: FileCoverage, b: FileCoverage) bool {
        return std.mem.order(u8, a.path, b.path) == .lt;
    }
    fn line(_: void, a: LineCoverage, b: LineCoverage) bool {
        return a.line < b.line;
    }
    fn function(_: void, a: FunctionCoverage, b: FunctionCoverage) bool {
        if (a.start_line != b.start_line) return a.start_line < b.start_line;
        if (a.start_pc != b.start_pc) return a.start_pc < b.start_pc;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
    fn branch(_: void, a: BranchCoverage, b: BranchCoverage) bool {
        return if (a.line != b.line) a.line < b.line else a.pc < b.pc;
    }
};

// --- tests ---

const TestResolver = struct {
    fn resolve(_: *anyopaque, pc: u32, _: []u8) ?Location {
        return switch (pc) {
            0x0200_0100 => .{
                .path = "src/main.zig",
                .line = 10,
                .function_name = "main",
                .function_start_line = 9,
                .function_start_pc = 0x0200_0100,
            },
            0x0200_0104 => .{
                .path = "src/main.zig",
                .line = 12,
                .function_name = "main",
                .function_start_line = 9,
                .function_start_pc = 0x0200_0100,
            },
            0x0200_0200 => .{
                .path = "src/driver.zig",
                .line = 42,
                .function_name = "step",
                .function_start_line = 40,
                .function_start_pc = 0x0200_0200,
            },
            else => null,
        };
    }
};

test "mapper groups PCs into sorted files, lines, functions, and branches" {
    var rec: cpu_coverage.Recorder = .{};
    rec.enable();
    rec.recordBlock(0x0200_0100);
    rec.recordBlock(0x0200_0100);
    rec.recordBlock(0x0200_0104);
    rec.recordBlock(0x0200_0200);
    rec.recordBlock(0x0200_9990);
    rec.recordBranch(0x0200_0104, true);
    rec.recordBranch(0x0200_0104, false);
    rec.recordBranch(0x0200_0200, true);

    var b_buf: [16]cpu_coverage.recorder.BlockHit = undefined;
    var br_buf: [16]cpu_coverage.recorder.BranchHit = undefined;
    const snap = rec.snapshot(&b_buf, &br_buf);

    var ctx: TestResolver = .{};
    var report = try buildWithResolver(
        std.testing.allocator,
        .{ .context = &ctx, .resolveFn = TestResolver.resolve },
        snap,
        .{
            .decisions_total = 2,
            .decisions_covered = 1,
            .conditions_total = 4,
            .conditions_covered = 3,
        },
    );
    defer report.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), report.files.len);
    try std.testing.expectEqualStrings("src/driver.zig", report.files[0].path);
    try std.testing.expectEqualStrings("src/main.zig", report.files[1].path);
    try std.testing.expectEqual(@as(u64, 1), report.unmapped_blocks);
    try std.testing.expectEqual(@as(u32, 3), report.totals.lines_found);
    try std.testing.expectEqual(@as(u32, 3), report.totals.lines_hit);
    try std.testing.expectEqual(@as(u32, 4), report.totals.branches_found);
    try std.testing.expectEqual(@as(u32, 3), report.totals.branches_hit);
    try std.testing.expectEqual(@as(u32, 2), report.totals.mcdc_decisions_total);
    try std.testing.expectEqual(@as(u32, 1), report.totals.mcdc_decisions_covered);
}

test "build with null image counts all hits as unmapped cleanly" {
    var rec: cpu_coverage.Recorder = .{};
    rec.enable();
    rec.recordBlock(0x0200_0010);
    rec.recordBranch(0x0200_0014, true);
    var b_buf: [8]cpu_coverage.recorder.BlockHit = undefined;
    var br_buf: [8]cpu_coverage.recorder.BranchHit = undefined;
    var report = try build(std.testing.allocator, null, rec.snapshot(&b_buf, &br_buf), null);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), report.files.len);
    try std.testing.expectEqual(@as(u64, 1), report.unmapped_blocks);
    try std.testing.expectEqual(@as(u64, 1), report.unmapped_branches);
}
