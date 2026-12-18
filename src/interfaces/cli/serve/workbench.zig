//! The explicitly enabled host workspace, persistent registry, and compiler outlive each connection.
const builtin = @import("builtin");
const std = @import("std");

const host = @import("ra8_host");
const ra8_rpc = @import("ra8_rpc");
const rpc = @import("ra8_rpc");

pub const Workbench = struct {
    registry: ?host.workspace.Registry = null,
    workspace: ?host.workspace.Workspace = null,
    runner: ?host.build.Runner = null,
    project: ?host.project.Project = null,
    io: ?std.Io = null,
    configured_compiler: ?[]const u8 = null,
    configured_cache_root: ?[]const u8 = null,
    cache_root: ?[]const u8 = null,
    managed: ?host.toolchain.provision.Result = null,
    compiler_owned: ?[]u8 = null,
    admitted_fresh: bool = false,

    pub fn open(self: *Workbench, io: std.Io, root: ?[]const u8, compiler: ?[]const u8) !void {
        return self.openWithCache(io, root, compiler, null);
    }

    pub fn openWithCache(
        self: *Workbench,
        io: std.Io,
        root: ?[]const u8,
        compiler: ?[]const u8,
        cache_root: ?[]const u8,
    ) !void {
        return self.openManaged(std.heap.page_allocator, io, null, root, compiler, cache_root, false);
    }

    pub fn openManaged(
        self: *Workbench,
        allocator: std.mem.Allocator,
        io: std.Io,
        env: ?*const std.process.Environ.Map,
        root: ?[]const u8,
        compiler: ?[]const u8,
        cache_root: ?[]const u8,
        enable_registry: bool,
    ) !void {
        errdefer self.close();
        self.io = io;
        self.configured_compiler = compiler;
        self.configured_cache_root = cache_root;
        self.cache_root = cache_root;
        if (enable_registry) {
            if (env) |env_map| try self.initRegistry(allocator, io, env_map);
        }
        if (root) |path| {
            if (self.registry) |*reg| {
                _ = try reg.attachExistingDir(path);
            } else {
                self.workspace = try host.workspace.Workspace.open(io, path);
            }
        }
        const active = self.activeWorkspace() orelse return;
        try self.initRunner(io, active, compiler, cache_root);
        self.project = .{
            .allocator = std.heap.page_allocator,
            .base = active,
            .backend_compiler = compiler orelse "",
            .toolchain_cache = cache_root,
        };
    }

    fn initRegistry(
        self: *Workbench,
        allocator: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
    ) !void {
        const store_dir = host.app_dirs.workspaces(allocator, env, host.app_dirs.native) catch |err| switch (err) {
            error.NoHome, error.RelativePath => return,
            else => return err,
        };
        defer allocator.free(store_dir);
        const home_key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
        const home_dir = env.get(home_key);
        self.registry = try host.workspace.Registry.init(allocator, io, store_dir, home_dir);
    }

    pub fn activeWorkspace(self: *Workbench) ?*host.workspace.Workspace {
        if (self.registry) |*reg| return reg.activeWorkspace();
        if (self.workspace) |*ws| return ws;
        return null;
    }

    fn initRunner(
        self: *Workbench,
        io: std.Io,
        ws: *host.workspace.Workspace,
        compiler: ?[]const u8,
        cache_root: ?[]const u8,
    ) !void {
        if (compiler) |tool| {
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const resolved = if (std.Io.Dir.cwd().realPathFile(io, tool, &path_buffer)) |n|
                path_buffer[0..n]
            else |_|
                tool;
            self.compiler_owned = try std.heap.page_allocator.dupe(u8, resolved);
            self.runner = try host.build.Runner.init(io, ws.dir, self.compiler_owned.?);
            self.runner.?.expected_version = "0.17.0";
            return;
        }
        const cache = cache_root orelse return;
        try host.toolchain.provision.separate(io, ws.dir, cache);
        self.managed = try host.toolchain.provision.resolve(std.heap.page_allocator, io, .{
            .host = try host.toolchain.provision.nativeHost(),
            .target = "ra8d2",
            .cache_root = cache,
            .offline = true,
        });
        self.admitted_fresh = true;
        self.runner = try host.build.Runner.init(io, ws.dir, self.managed.?.compiler_path);
        self.runner.?.expected_version = self.managed.?.compiler_version;
        self.runner.?.admission = .{ .context = self, .check = checkManaged };
    }

    pub fn bind(self: *Workbench, context: anytype) void {
        if (self.registry) |*reg| context.workspace_registry = reg;
        if (self.activeWorkspace()) |workspace| context.workspace = workspace;
        if (self.runner) |*runner| context.build_runner = runner;
        context.project_base_workspace = context.workspace;
        context.project_base_runner = context.build_runner;
        if (self.project) |*project| context.project = project;
        context.workspace_sync = .{
            .context = self,
            .can_build = self.configured_compiler != null or self.configured_cache_root != null,
            .syncFn = syncWorkspace,
        };
    }

    fn syncWorkspace(ctx: *anyopaque, context: *rpc.session.handlers.Context) void {
        const self: *Workbench = @ptrCast(@alignCast(ctx));
        self.clearRunnerState();
        context.build_runner = null;
        context.project_base_runner = null;
        context.project = null;
        const active = self.activeWorkspace() orelse return;
        if (self.io) |io_val| {
            self.initRunner(io_val, active, self.configured_compiler, self.configured_cache_root) catch |err| {
                std.log.err("serve: workspace build init failed: {s}", .{@errorName(err)});
            };
        }
        self.project = .{
            .allocator = std.heap.page_allocator,
            .base = active,
            .backend_compiler = self.configured_compiler orelse "",
            .toolchain_cache = self.configured_cache_root,
        };
        if (self.runner) |*runner| context.build_runner = runner;
        context.project_base_runner = context.build_runner;
        if (self.project) |*project| context.project = project;
    }

    fn clearRunnerState(self: *Workbench) void {
        if (self.project) |*project| project.close();
        self.project = null;
        if (self.runner) |*runner| runner.clear();
        self.runner = null;
        if (self.managed) |held| std.heap.page_allocator.free(held.compiler_path);
        if (self.compiler_owned) |path| std.heap.page_allocator.free(path);
        self.managed = null;
        self.compiler_owned = null;
        self.admitted_fresh = false;
    }

    pub fn close(self: *Workbench) void {
        self.clearRunnerState();
        if (self.workspace) |*workspace| workspace.close();
        if (self.registry) |*reg| reg.deinit();
        self.workspace = null;
        self.registry = null;
        self.io = null;
        self.configured_compiler = null;
        self.configured_cache_root = null;
        self.cache_root = null;
    }

    fn checkManaged(context: *anyopaque) !void {
        const self: *Workbench = @ptrCast(@alignCast(context));
        if (@atomicRmw(bool, &self.admitted_fresh, .Xchg, false, .acq_rel)) return;
        const active = self.activeWorkspace() orelse return error.WorkspaceRequired;
        const result = try host.toolchain.provision.resolve(std.heap.page_allocator, active.io, .{
            .host = try host.toolchain.provision.nativeHost(),
            .target = "ra8d2",
            .cache_root = self.cache_root,
            .offline = true,
        });
        defer std.heap.page_allocator.free(result.compiler_path);
        if (!std.mem.eql(u8, result.compiler_path, self.managed.?.compiler_path) or
            !std.mem.eql(u8, &result.compiler_sha256, &self.managed.?.compiler_sha256)) return error.CompilerChanged;
    }

    pub fn unbind(_: *Workbench, context: anytype) void {
        rpc.project.forget(context);
        rpc.build.forget(context);
        context.project = null;
        context.workspace = null;
        context.workspace_registry = null;
        context.build_runner = null;
        context.project_base_workspace = null;
        context.project_base_runner = null;
        context.workspace_sync = null;
    }
};

test "workbench initializes build_runner and project dynamically when workspace.create opens a workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const home_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "home" });
    const proj_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "proj" });
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, "proj", .default_dir);

    const compiler = if (builtin.os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    if (builtin.os.tag == .windows) {
        try env_map.put("USERPROFILE", home_dir);
        try env_map.put("LOCALAPPDATA", home_dir);
    } else {
        try env_map.put("HOME", home_dir);
        try env_map.put("XDG_DATA_HOME", home_dir);
    }

    var workbench: Workbench = .{};
    try workbench.openManaged(gpa, io, &env_map, null, compiler, null, true);
    defer workbench.close();

    var scratch: [ra8_rpc.session.rpc.max_payload]u8 = undefined;
    var context: ra8_rpc.session.handlers.Context = .{ .scratch = &scratch };
    workbench.bind(&context);
    defer workbench.unbind(&context);

    try std.testing.expect(context.workspace == null);
    try std.testing.expect(context.build_runner == null);
    try std.testing.expect(context.workspace_sync != null);
    try std.testing.expect(context.workspace_sync.?.can_build);

    const created = ra8_rpc.workspace.create(&context, .{
        .name = "Dynamic Build WS",
        .root = proj_dir,
        .preset = "ra8d2",
    });
    try std.testing.expect(created == .ok);
    try std.testing.expect(context.workspace != null);
    try std.testing.expect(context.build_runner != null);
    try std.testing.expect(context.project != null);
}
