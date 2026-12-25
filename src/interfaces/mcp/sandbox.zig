//! OS-level process confinement & dirfd-jailed `--elf-root` file loader for
//! MCP Mode 1 Ephemeral Sandbox (RFC 0001 Rev 2 section 2.2, section 6.2).
const builtin = @import("builtin");
const std = @import("std");

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_capsule_bytes: usize = (1024 * 1024) - 256;

pub const JailError = error{
    PathTraversal,
    AbsolutePathForbidden,
    UncOrAdsForbidden,
    InvalidPathCharacter,
    SymlinkForbidden,
    NotARegularFile,
    FileTooLarge,
    NotAnArm32Elf,
};

/// Validates a relative path under `--elf-root` before any filesystem lookup.
/// Rejects absolute paths, `..`, Windows drive/UNC/ADS prefixes, NUL bytes, and empty segments.
pub fn validateRelativePath(rel_path: []const u8) JailError!void {
    if (rel_path.len == 0) return error.InvalidPathCharacter;
    if (rel_path[0] == '/' or rel_path[0] == '\\') return error.AbsolutePathForbidden;
    if (rel_path.len >= 2 and rel_path[1] == ':') return error.AbsolutePathForbidden;
    for (rel_path) |c| {
        if (c == 0) return error.InvalidPathCharacter;
        if (c == ':') return error.UncOrAdsForbidden;
    }
    var it = std.mem.splitAny(u8, rel_path, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.PathTraversal;
        }
    }
}

/// Dirfd-jailed file reader scoped strictly to an explicit `--elf-root` directory.
/// Traverses every intermediate directory component with `.follow_symlinks = false`.
pub const ElfJail = struct {
    io: std.Io,
    root_dir: std.Io.Dir,

    pub fn open(io: std.Io, root_path: []const u8) !ElfJail {
        const dir = try std.Io.Dir.cwd().openDir(io, root_path, .{});
        return .{ .io = io, .root_dir = dir };
    }

    pub fn close(self: *ElfJail) void {
        self.root_dir.close(self.io);
    }

    fn openConfinedFile(self: *const ElfJail, rel_path: []const u8) !std.Io.File {
        try validateRelativePath(rel_path);
        var cur = self.root_dir;
        var owned_cur = false;
        defer if (owned_cur) cur.close(self.io);

        var it = std.mem.splitAny(u8, rel_path, "/\\");
        var prev = it.next() orelse return error.InvalidPathCharacter;
        while (it.next()) |next_seg| {
            const next_dir = cur.openDir(self.io, prev, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.SymLinkLoop, error.NotDir => return error.SymlinkForbidden,
                else => return err,
            };
            if (owned_cur) cur.close(self.io);
            cur = next_dir;
            owned_cur = true;
            prev = next_seg;
        }
        return cur.openFile(self.io, prev, .{
            .mode = .read_only,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop => error.SymlinkForbidden,
            else => err,
        };
    }

    /// Reads a regular, non-symlink file inside `--elf-root` up to `max_bytes`.
    pub fn readBoundedFile(
        self: *const ElfJail,
        allocator: std.mem.Allocator,
        rel_path: []const u8,
        max_bytes: usize,
    ) ![]u8 {
        var file = try self.openConfinedFile(rel_path);
        defer file.close(self.io);

        const st = try file.stat(self.io);
        if (st.kind != .file) return error.NotARegularFile;
        if (st.size == 0 or st.size > max_bytes) return error.FileTooLarge;

        const bytes = try allocator.alloc(u8, @intCast(st.size));
        errdefer allocator.free(bytes);
        var rbuf: [4096]u8 = undefined;
        var r = file.reader(self.io, &rbuf);
        try r.interface.readSliceAll(bytes);
        return bytes;
    }

    /// Reads a regular, non-symlink ARM32 ELF inside `--elf-root`, capped at `max_elf_bytes`.
    pub fn readElf(self: *const ElfJail, allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
        const bytes = try self.readBoundedFile(allocator, rel_path, max_elf_bytes);
        errdefer allocator.free(bytes);
        if (!isValidArm32Elf(bytes)) return error.NotAnArm32Elf;
        return bytes;
    }
};

/// Verifies ELF32 little-endian ARM (`EM_ARM = 40`) magic and header.
pub fn validateArm32Elf(bytes: []const u8) JailError!void {
    if (!isValidArm32Elf(bytes)) return error.NotAnArm32Elf;
}

pub fn isValidArm32Elf(bytes: []const u8) bool {
    if (bytes.len < 52) return false;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return false;
    if (bytes[4] != 1 or bytes[5] != 1) return false; // ELFCLASS32, ELFDATA2LSB
    const e_machine = std.mem.readInt(u16, bytes[18..20], .little);
    return e_machine == 40; // EM_ARM
}

pub const SandboxReport = struct {
    os: []const u8,
    no_new_privs: bool = false,
    fs_confined: bool = false,
    job_object: bool = false,
};

/// Best-effort OS-native process confinement for Mode 1 Ephemeral Sandbox.
pub fn applyOsConfinement(
    elf_jail: ?*const ElfJail,
    prompts_dir: ?*const std.Io.Dir,
    ram_budget_bytes: u64,
) SandboxReport {
    return switch (builtin.os.tag) {
        .linux => applyLinuxConfinement(elf_jail, prompts_dir),
        .windows => applyWindowsConfinement(ram_budget_bytes),
        .macos => .{ .os = "macos" },
        else => .{ .os = @tagName(builtin.os.tag) },
    };
}

fn applyLinuxConfinement(elf_jail: ?*const ElfJail, prompts_dir: ?*const std.Io.Dir) SandboxReport {
    var report: SandboxReport = .{ .os = "linux" };
    if (builtin.os.tag != .linux) return report;

    const linux = std.os.linux;
    const rc = linux.prctl(38, 1, 0, 0, 0); // PR_SET_NO_NEW_PRIVS
    report.no_new_privs = (linux.errno(rc) == .SUCCESS);
    report.fs_confined = applyLandlock(elf_jail, prompts_dir);
    return report;
}

fn applyLandlock(elf_jail: ?*const ElfJail, prompts_dir: ?*const std.Io.Dir) bool {
    if (builtin.os.tag != .linux) return false;
    const linux = std.os.linux;
    const RulesetAttr = extern struct { handled_access_fs: u64 };
    const PathBeneathAttr = extern struct { allowed_access: u64, parent_fd: i32 };

    const fs_read: u64 = (1 << 2) | (1 << 3);
    const fs_all_v1: u64 = (1 << 13) - 1;
    var attr: RulesetAttr = .{ .handled_access_fs = fs_all_v1 };

    const sys_create: linux.SYS = .landlock_create_ruleset;
    const fd_rc = linux.syscall3(sys_create, @intFromPtr(&attr), @sizeOf(RulesetAttr), 0);
    if (linux.errno(fd_rc) != .SUCCESS) return false;
    const ruleset_fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(ruleset_fd);

    const sys_add: linux.SYS = .landlock_add_rule;
    if (elf_jail) |jail| {
        var rule: PathBeneathAttr = .{ .allowed_access = fs_read, .parent_fd = jail.root_dir.handle };
        _ = linux.syscall4(sys_add, @intCast(ruleset_fd), 1, @intFromPtr(&rule), 0);
    }
    if (prompts_dir) |pdir| {
        var prule: PathBeneathAttr = .{ .allowed_access = fs_read, .parent_fd = pdir.handle };
        _ = linux.syscall4(sys_add, @intCast(ruleset_fd), 1, @intFromPtr(&prule), 0);
    }

    const sys_restrict: linux.SYS = .landlock_restrict_self;
    const res = linux.syscall2(sys_restrict, @intCast(ruleset_fd), 0);
    return linux.errno(res) == .SUCCESS;
}

const WinJobLimitBasic = extern struct {
    per_process_user_time_limit: i64 = 0,
    per_job_user_time_limit: i64 = 0,
    limit_flags: u32 = 0,
    minimum_working_set_size: usize = 0,
    maximum_working_set_size: usize = 0,
    active_process_limit: u32 = 0,
    affinity: usize = 0,
    priority_class: u32 = 0,
    scheduling_class: u32 = 0,
};

const WinIoCounters = extern struct {
    read_op: u64 = 0,
    write_op: u64 = 0,
    other_op: u64 = 0,
    read_xfr: u64 = 0,
    write_xfr: u64 = 0,
    other_xfr: u64 = 0,
};

const WinJobLimitExtended = extern struct {
    basic: WinJobLimitBasic = .{},
    io_info: WinIoCounters = .{},
    process_memory_limit: usize = 0,
    job_memory_limit: usize = 0,
    peak_process_memory_used: usize = 0,
    peak_job_memory_used: usize = 0,
};

const WinKernel32 = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(
        std.os.windows.HANDLE,
        u32,
        *const anyopaque,
        u32,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(
        std.os.windows.HANDLE,
        std.os.windows.HANDLE,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) std.os.windows.HANDLE;
} else struct {};

fn applyWindowsConfinement(ram_budget_bytes: u64) SandboxReport {
    var report: SandboxReport = .{ .os = "windows" };
    if (builtin.os.tag != .windows) return report;

    const job = WinKernel32.CreateJobObjectW(null, null) orelse return report;
    var ext: WinJobLimitExtended = .{};
    ext.basic.limit_flags = 0x0000_2000 | 0x0000_0008 | 0x0000_0100;
    ext.basic.active_process_limit = 1;
    const cap: u64 = @max(ram_budget_bytes * 2, 512 * 1024 * 1024);
    ext.process_memory_limit = @intCast(@min(cap, std.math.maxInt(usize)));

    if (WinKernel32.SetInformationJobObject(job, 9, &ext, @sizeOf(WinJobLimitExtended)) == 0) {
        return report;
    }
    if (WinKernel32.AssignProcessToJobObject(job, WinKernel32.GetCurrentProcess()) != 0) {
        report.job_object = true;
    }
    return report;
}

test "validateRelativePath blocks traversal, absolute, UNC, ADS, and NUL" {
    try validateRelativePath("firmware/app.elf");
    try std.testing.expectError(error.PathTraversal, validateRelativePath("../escape.elf"));
    try std.testing.expectError(error.PathTraversal, validateRelativePath("a/../b.elf"));
    try std.testing.expectError(error.AbsolutePathForbidden, validateRelativePath("/etc/passwd"));
    try std.testing.expectError(error.AbsolutePathForbidden, validateRelativePath("C:\\fw.elf"));
    try std.testing.expectError(error.AbsolutePathForbidden, validateRelativePath("\\\\server\\share\\fw.elf"));
    try std.testing.expectError(error.UncOrAdsForbidden, validateRelativePath("fw.elf:stream"));
    try std.testing.expectError(error.InvalidPathCharacter, validateRelativePath("fw\x00.elf"));
}

test "ElfJail rejects intermediate directory symlink escape" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const base = try std.fmt.allocPrint(gpa, ".zig-cache/mcp-jail-test-{s}", .{hex});
    defer gpa.free(base);
    const root_path = try std.fmt.allocPrint(gpa, "{s}/root", .{base});
    defer gpa.free(root_path);
    const outside_path = try std.fmt.allocPrint(gpa, "{s}/outside", .{base});
    defer gpa.free(outside_path);

    try std.Io.Dir.cwd().createDirPath(io, root_path);
    try std.Io.Dir.cwd().createDirPath(io, outside_path);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        std.log.debug("sandbox test cleanup failed: {s}", .{@errorName(err)});
    };

    var elf_stub: [64]u8 = @splat(0);
    @memcpy(elf_stub[0..4], "\x7fELF");
    elf_stub[4] = 1;
    elf_stub[5] = 1;
    std.mem.writeInt(u16, elf_stub[18..20], 40, .little);

    const secret_elf = try std.fmt.allocPrint(gpa, "{s}/fw.elf", .{outside_path});
    defer gpa.free(secret_elf);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = secret_elf, .data = &elf_stub });

    var root_dir = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root_dir.close(io);
    try root_dir.symLink(io, "../outside", "sub", .{ .is_directory = true });

    var jail = try ElfJail.open(io, root_path);
    defer jail.close();
    try std.testing.expectError(error.SymlinkForbidden, jail.readElf(gpa, "sub/fw.elf"));
}
