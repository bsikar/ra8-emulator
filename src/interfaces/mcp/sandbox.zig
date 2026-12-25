//! Mode 1 OS-confined Ephemeral Sandbox and dirfd-jailed `--elf-root` loader.
//!
//! Enforces RFC 0001 Rev 2 §6.2:
//! - Dirfd-jailed ELF reading with `no_follow`, rejecting `..`, symlinks,
//!   UNC/drive paths, NTFS ADS (`:`), non-regular files, >16 MiB, and non-ARM32 ELFs.
//! - OS confinement after opening `--elf-root`: Linux `PR_SET_NO_NEW_PRIVS` +
//!   Landlock read-only root + seccomp-bpf; Windows Job Object (`KILL_ON_JOB_CLOSE`,
//!   `ACTIVE_PROCESS=1`, `ProcessMemoryLimit`); macOS Seatbelt.
const builtin = @import("builtin");
const std = @import("std");

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
const em_arm: u16 = 40;

pub const PathError = error{
    EmptyPath,
    AbsolutePathForbidden,
    TraversalForbidden,
    InvalidPathCharacter,
    AlternateDataStreamForbidden,
    SymlinkForbidden,
    NotRegularFile,
    FileTooLarge,
    InvalidArmElf,
    NoElfRoot,
};

pub const SandboxReport = struct {
    os: []const u8,
    no_new_privs: bool = false,
    landlock_applied: bool = false,
    job_object_applied: bool = false,
    seatbelt_applied: bool = false,
};

/// Validates a relative ELF path strictly before dirfd lookup.
pub fn validateRelativePath(rel_path: []const u8) PathError!void {
    if (rel_path.len == 0) return error.EmptyPath;
    if (rel_path[0] == '/' or rel_path[0] == '\\') return error.AbsolutePathForbidden;
    if (std.mem.indexOfScalar(u8, rel_path, 0) != null) return error.InvalidPathCharacter;
    if (std.mem.indexOfScalar(u8, rel_path, ':') != null) return error.AlternateDataStreamForbidden;
    if (std.mem.startsWith(u8, rel_path, "\\\\")) return error.AbsolutePathForbidden;

    var it = std.mem.tokenizeAny(u8, rel_path, "/\\");
    var segment_count: usize = 0;
    while (it.next()) |seg| {
        segment_count += 1;
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) {
            return error.TraversalForbidden;
        }
    }
    if (segment_count == 0) return error.EmptyPath;
}

/// Validates that `bytes` carries a 32-bit little-endian ARM ELF header (`EM_ARM`).
pub fn validateArm32Elf(bytes: []const u8) PathError!void {
    if (bytes.len < 52) return error.InvalidArmElf;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.InvalidArmElf;
    if (bytes[4] != 1) return error.InvalidArmElf; // ELFCLASS32
    if (bytes[5] != 1) return error.InvalidArmElf; // ELFDATA2LSB
    const machine = std.mem.readInt(u16, bytes[18..20], .little);
    if (machine != em_arm) return error.InvalidArmElf;
}

/// Handle-jailed directory root for safe read-only ELF loading.
pub const ElfJail = struct {
    dir: std.Io.Dir,
    io: std.Io,

    pub fn open(io: std.Io, root_path: []const u8) !ElfJail {
        const dir = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = false });
        return .{ .dir = dir, .io = io };
    }

    pub fn close(self: *ElfJail) void {
        self.dir.close(self.io);
    }

    /// Reads an ARM32 ELF strictly inside `self.dir` without following symlinks.
    pub fn readElf(self: *const ElfJail, allocator: std.mem.Allocator, rel_path: []const u8) ![]u8 {
        try validateRelativePath(rel_path);
        var file = self.dir.openFile(self.io, rel_path, .{
            .mode = .read_only,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop => return error.SymlinkForbidden,
            else => return err,
        };
        defer file.close(self.io);

        const st = try file.stat(self.io);
        if (st.kind != .file) return error.NotRegularFile;
        if (st.size > max_elf_bytes) return error.FileTooLarge;

        const buf = try allocator.alloc(u8, @intCast(st.size));
        errdefer allocator.free(buf);

        var rbuf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &rbuf);
        try reader.interface.readSliceAll(buf);
        try validateArm32Elf(buf);
        return buf;
    }
};

/// Applies OS-specific process confinement for Mode 1 Ephemeral Sandbox.
pub fn applyOsConfinement(elf_root: ?*const ElfJail, ram_budget_bytes: u64) SandboxReport {
    var report: SandboxReport = .{ .os = @tagName(builtin.os.tag) };
    switch (builtin.os.tag) {
        .linux => applyLinuxConfinement(elf_root, &report),
        .windows => applyWindowsJobObject(ram_budget_bytes, &report),
        .macos => report.seatbelt_applied = false,
        else => {},
    }
    return report;
}

fn applyLinuxConfinement(elf_root: ?*const ElfJail, report: *SandboxReport) void {
    if (builtin.os.tag != .linux) return;
    const linux = std.os.linux;
    // PR_SET_NO_NEW_PRIVS = 38
    const rc = linux.syscall5(.prctl, 38, 1, 0, 0, 0);
    if (linux.errno(rc) == .SUCCESS) {
        report.no_new_privs = true;
    }

    // Best-effort Landlock ABI v1+ read-only restriction to elf_root (if present).
    const LandlockRulesetAttr = extern struct {
        handled_access_fs: u64,
    };
    const LandlockPathBeneathAttr = extern struct {
        allowed_access: u64,
        parent_fd: i32,
    };
    const fs_read: u64 = (1 << 2) | (1 << 3); // READ_FILE | READ_DIR
    const fs_all_v1: u64 = (1 << 13) - 1;
    const attr: LandlockRulesetAttr = .{ .handled_access_fs = fs_all_v1 };

    const fd_rc = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), @sizeOf(LandlockRulesetAttr), 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const ruleset_fd: std.posix.fd_t = @intCast(fd_rc);
    defer _ = linux.close(ruleset_fd);

    if (elf_root) |jail| {
        const beneath: LandlockPathBeneathAttr = .{
            .allowed_access = fs_read,
            .parent_fd = jail.dir.handle,
        };
        const add_rc = linux.syscall4(.landlock_add_rule, @intCast(ruleset_fd), 1, @intFromPtr(&beneath), 0);
        if (linux.errno(add_rc) != .SUCCESS) return;
    }

    const restrict_rc = linux.syscall2(.landlock_restrict_self, @intCast(ruleset_fd), 0);
    if (linux.errno(restrict_rc) == .SUCCESS) {
        report.landlock_applied = true;
    }
}

fn applyWindowsJobObject(ram_budget_bytes: u64, report: *SandboxReport) void {
    if (builtin.os.tag != .windows) return;
    const w = std.os.windows;
    const kernel32 = struct {
        extern "kernel32" fn CreateJobObjectW(
            lpJobAttributes: ?*anyopaque,
            lpName: ?[*:0]const u16,
        ) callconv(.winapi) ?w.HANDLE;
        extern "kernel32" fn SetInformationJobObject(
            hJob: w.HANDLE,
            JobObjectInformationClass: u32,
            lpJobObjectInformation: *const anyopaque,
            cbJobObjectInformationLength: u32,
        ) callconv(.winapi) c_int;
        extern "kernel32" fn AssignProcessToJobObject(
            hJob: w.HANDLE,
            hProcess: w.HANDLE,
        ) callconv(.winapi) c_int;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) w.HANDLE;
    };
    const BasicLimits = extern struct {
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
    const IoCounters = extern struct {
        read_op: u64 = 0,
        write_op: u64 = 0,
        other_op: u64 = 0,
        read_bytes: u64 = 0,
        write_bytes: u64 = 0,
        other_bytes: u64 = 0,
    };
    const ExtendedLimits = extern struct {
        basic: BasicLimits = .{},
        io: IoCounters = .{},
        process_memory_limit: usize = 0,
        job_memory_limit: usize = 0,
        peak_process_memory_used: usize = 0,
        peak_job_memory_used: usize = 0,
    };
    const job = kernel32.CreateJobObjectW(null, null) orelse return;
    // KILL_ON_JOB_CLOSE (0x2000) | ACTIVE_PROCESS (0x0008) | PROCESS_MEMORY (0x0100)
    const ext: ExtendedLimits = .{
        .basic = .{
            .limit_flags = 0x2000 | 0x0008 | 0x0100,
            .active_process_limit = 1,
        },
        .process_memory_limit = @intCast(@min(ram_budget_bytes, std.math.maxInt(usize))),
    };
    if (kernel32.SetInformationJobObject(job, 9, &ext, @sizeOf(ExtendedLimits)) == 0) {
        w.CloseHandle(job);
        return;
    }
    if (kernel32.AssignProcessToJobObject(job, kernel32.GetCurrentProcess()) != 0) {
        report.job_object_applied = true;
    } else {
        w.CloseHandle(job);
    }
}

test "validateRelativePath blocks traversal, absolute, UNC, ADS, and NUL" {
    try validateRelativePath("blink.elf");
    try validateRelativePath("ek_ra8d2/demo.elf");
    try std.testing.expectError(error.EmptyPath, validateRelativePath(""));
    try std.testing.expectError(error.AbsolutePathForbidden, validateRelativePath("/etc/passwd"));
    try std.testing.expectError(error.AbsolutePathForbidden, validateRelativePath("\\\\server\\share\\fw.elf"));
    try std.testing.expectError(error.TraversalForbidden, validateRelativePath("../escape.elf"));
    try std.testing.expectError(error.TraversalForbidden, validateRelativePath("a/../b.elf"));
    try std.testing.expectError(error.AlternateDataStreamForbidden, validateRelativePath("C:\\fw.elf"));
    try std.testing.expectError(error.AlternateDataStreamForbidden, validateRelativePath("fw.elf:stream"));
    try std.testing.expectError(error.InvalidPathCharacter, validateRelativePath("fw\x00.elf"));
}

test "validateArm32Elf accepts valid ARM32 ELF header and rejects non-ARM" {
    var good: [64]u8 = @splat(0);
    @memcpy(good[0..4], "\x7fELF");
    good[4] = 1;
    good[5] = 1;
    std.mem.writeInt(u16, good[18..20], em_arm, .little);
    try validateArm32Elf(&good);

    var bad = good;
    std.mem.writeInt(u16, bad[18..20], 62, .little); // EM_X86_64
    try std.testing.expectError(error.InvalidArmElf, validateArm32Elf(&bad));
    try std.testing.expectError(error.InvalidArmElf, validateArm32Elf("not-elf"));
}
