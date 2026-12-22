//! Bounded PTY slot manager owned by a single served daemon.
const builtin = @import("builtin");
const std = @import("std");

const pty = @import("pty.zig");

pub const max_sessions: usize = 4;

pub const Event = union(enum) {
    data: struct { id: u32, len: usize },
    exit: struct { id: u32, code: i32 },
};

const Slot = struct {
    id: u32 = 0,
    term: ?pty.Pty = null,
    exit_sent: bool = false,
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    shell_z: [:0]u8,
    root_z: ?[:0]u8 = null,
    slots: [max_sessions]Slot = .{ .{}, .{}, .{}, .{} },
    next_id: u32 = 1,
    poll_cursor: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        workspace_root: ?[]const u8,
        env: *const std.process.Environ.Map,
    ) !Manager {
        const chosen_shell = if (env.get("SHELL")) |s| if (s.len > 0) s else "/bin/sh" else "/bin/sh";
        const shell_z = try dupeSentinel(allocator, chosen_shell);
        errdefer freeSentinel(allocator, shell_z);
        const root_z = if (workspace_root) |ws| try dupeSentinel(allocator, ws) else null;
        return .{
            .allocator = allocator,
            .shell_z = shell_z,
            .root_z = root_z,
        };
    }

    pub fn deinit(self: *Manager) void {
        self.closeAll();
        freeSentinel(self.allocator, self.shell_z);
        if (self.root_z) |r| freeSentinel(self.allocator, r);
    }

    pub fn setRoot(self: *Manager, workspace_root: ?[]const u8) !void {
        if (self.root_z) |old| freeSentinel(self.allocator, old);
        self.root_z = if (workspace_root) |ws| try dupeSentinel(self.allocator, ws) else null;
    }

    pub fn open(self: *Manager, cols: u16, rows: u16, rel_cwd: []const u8) !u32 {
        if (!pty.supported) return error.Unsupported;
        const slot_idx = self.freeSlotIndex() orelse return error.TooManyShells;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_z = try self.resolveCwdZ(rel_cwd, &cwd_buf);
        const term = try pty.Pty.spawn(.{
            .shell_z = self.shell_z.ptr,
            .cwd_z = cwd_z,
            .cols = cols,
            .rows = rows,
        });
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        self.slots[slot_idx] = .{ .id = id, .term = term, .exit_sent = false };
        return id;
    }

    pub fn write(self: *Manager, id: u32, bytes: []const u8) !void {
        const slot = self.findSlot(id) orelse return error.UnknownShell;
        if (slot.term) |*t| try t.writeAll(bytes) else return error.UnknownShell;
    }

    pub fn resize(self: *Manager, id: u32, cols: u16, rows: u16) !void {
        const slot = self.findSlot(id) orelse return error.UnknownShell;
        if (slot.term) |*t| try t.resize(cols, rows) else return error.UnknownShell;
    }

    pub fn close(self: *Manager, id: u32) !void {
        const slot = self.findSlot(id) orelse return error.UnknownShell;
        if (slot.term) |*t| t.close();
        slot.* = .{};
    }

    pub fn closeAll(self: *Manager) void {
        for (&self.slots) |*slot| {
            if (slot.term) |*t| t.close();
            slot.* = .{};
        }
    }

    pub fn pollNext(self: *Manager, buf: []u8) ?Event {
        for (0..max_sessions) |_| {
            const idx = self.poll_cursor;
            self.poll_cursor = (idx + 1) % max_sessions;
            if (pollSlot(&self.slots[idx], buf)) |ev| return ev;
        }
        return null;
    }

    fn pollSlot(slot: *Slot, buf: []u8) ?Event {
        const term = &(slot.term orelse return null);
        const read_opt = term.readNonBlocking(buf) catch |err| blk: {
            std.log.debug("shell: pty read failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (read_opt) |len| {
            if (len > 0) return .{ .data = .{ .id = slot.id, .len = len } };
        }
        if (slot.exit_sent) return null;
        const code = term.pollExit() orelse return null;
        slot.exit_sent = true;
        return .{ .exit = .{ .id = slot.id, .code = code } };
    }

    fn freeSlotIndex(self: *const Manager) ?usize {
        for (self.slots, 0..) |slot, i| {
            if (slot.term == null) return i;
        }
        return null;
    }

    fn findSlot(self: *Manager, id: u32) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.term != null and slot.id == id) return slot;
        }
        return null;
    }

    fn resolveCwdZ(self: *const Manager, rel_cwd: []const u8, buf: *[std.fs.max_path_bytes]u8) !?[*:0]const u8 {
        if (!pty.supported) return error.Unsupported;
        if (rel_cwd.len == 0) return if (self.root_z) |r| r.ptr else null;
        if (std.mem.indexOfScalar(u8, rel_cwd, 0) != null or std.fs.path.isAbsolute(rel_cwd)) {
            return error.InvalidPath;
        }
        var parts = std.mem.splitAny(u8, rel_cwd, "/\\");
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
        }
        const slice = if (self.root_z) |r|
            try std.fmt.bufPrint(buf, "{s}/{s}", .{ r, rel_cwd })
        else
            try std.fmt.bufPrint(buf, "{s}", .{rel_cwd});
        if (slice.len >= buf.len) return error.NameTooLong;
        buf[slice.len] = 0;
        const cwd_z = buf[0..slice.len :0];
        try confine(if (self.root_z) |r| r.ptr else ".", cwd_z);
        return cwd_z.ptr;
    }

    /// Reject a cwd whose symlinks resolve outside `root_z`'s real path.
    fn confine(root_z: [*:0]const u8, cwd_z: [*:0]const u8) !void {
        var real_root: [std.fs.max_path_bytes]u8 = undefined;
        var real_cwd: [std.fs.max_path_bytes]u8 = undefined;
        const root = std.c.realpath(root_z, &real_root) orelse return error.InvalidPath;
        const cwd = std.c.realpath(cwd_z, &real_cwd) orelse return error.InvalidPath;
        const root_path = std.mem.span(root);
        const cwd_path = std.mem.span(cwd);
        const inside = std.mem.eql(u8, root_path, "/") or
            (std.mem.startsWith(u8, cwd_path, root_path) and
                (cwd_path.len == root_path.len or cwd_path[root_path.len] == '/'));
        if (!inside) return error.InvalidPath;
    }
};

fn dupeSentinel(allocator: std.mem.Allocator, bytes: []const u8) ![:0]u8 {
    const out = try allocator.alloc(u8, bytes.len + 1);
    @memcpy(out[0..bytes.len], bytes);
    out[bytes.len] = 0;
    return out[0..bytes.len :0];
}

fn freeSentinel(allocator: std.mem.Allocator, buf: [:0]u8) void {
    allocator.free(buf.ptr[0 .. buf.len + 1]);
}

test "host shell manager spawns interactive pty and streams command output on linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELL", "/bin/sh");

    var mgr = try Manager.init(std.testing.allocator, null, &env);
    defer mgr.deinit();

    const id = try mgr.open(80, 24, "");
    try mgr.resize(id, 100, 30);
    try mgr.write(id, "echo PTY_MARKER_42; exit 0\n");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var saw_marker = false;
    var saw_exit = false;
    var buf: [1024]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 400 and (!saw_marker or !saw_exit)) : (attempts += 1) {
        while (mgr.pollNext(&buf)) |ev| {
            switch (ev) {
                .data => |d| {
                    try out.appendSlice(std.testing.allocator, buf[0..d.len]);
                    if (std.mem.indexOf(u8, out.items, "PTY_MARKER_42") != null) saw_marker = true;
                },
                .exit => |x| {
                    try std.testing.expectEqual(id, x.id);
                    try std.testing.expectEqual(@as(i32, 0), x.code);
                    saw_exit = true;
                },
            }
        }
        if (!saw_marker or !saw_exit) std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(saw_marker);
    try std.testing.expect(saw_exit);
}

test "shell cwd resolves inside the workspace and refuses dotdot, absolute, and symlink escapes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "v1..v2/inner");
    try tmp.dir.symLink(io, "/", "escape", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var mgr = try Manager.init(std.testing.allocator, root, &env);
    defer mgr.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;

    const ok = (try mgr.resolveCwdZ("v1..v2/inner", &buf)).?;
    try std.testing.expect(std.mem.endsWith(u8, std.mem.span(ok), "v1..v2/inner"));
    try std.testing.expectError(error.InvalidPath, mgr.resolveCwdZ("../x", &buf));
    try std.testing.expectError(error.InvalidPath, mgr.resolveCwdZ("v1..v2/../..", &buf));
    try std.testing.expectError(error.InvalidPath, mgr.resolveCwdZ("/etc", &buf));
    try std.testing.expectError(error.InvalidPath, mgr.resolveCwdZ("escape", &buf));
    try std.testing.expectError(error.InvalidPath, mgr.resolveCwdZ("missing", &buf));
}

test "pty close reaps a shell that ignores SIGTERM without hanging" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var term = try pty.Pty.spawn(.{});
    try term.writeAll("trap '' HUP TERM; echo ready\n");
    var buf: [256]u8 = undefined;
    var seen: usize = 0;
    var attempts: usize = 0;
    while (attempts < 200 and seen == 0) : (attempts += 1) {
        seen = (term.readNonBlocking(&buf) catch null) orelse 0;
        if (seen == 0) std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch break;
    }
    term.close();
    try std.testing.expect(term.exited);
}
