//! Bounded PTY slot manager owned by a single served daemon.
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

    pub fn init(allocator: std.mem.Allocator, workspace_root: ?[]const u8, env: *const std.process.Environ.Map) !Manager {
        const chosen_shell = if (env.get("SHELL")) |s| if (s.len > 0) s else "/bin/sh" else "/bin/sh";
        const shell_z = try allocator.dupeZ(u8, chosen_shell);
        errdefer allocator.free(shell_z);
        const root_z = if (workspace_root) |ws| try allocator.dupeZ(u8, ws) else null;
        return .{
            .allocator = allocator,
            .shell_z = shell_z,
            .root_z = root_z,
        };
    }

    pub fn deinit(self: *Manager) void {
        self.closeAll();
        self.allocator.free(self.shell_z);
        if (self.root_z) |r| self.allocator.free(r);
    }

    pub fn setRoot(self: *Manager, workspace_root: ?[]const u8) !void {
        if (self.root_z) |old| self.allocator.free(old);
        self.root_z = if (workspace_root) |ws| try self.allocator.dupeZ(u8, ws) else null;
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
            const slot = &self.slots[idx];
            if (slot.term == null) continue;
            const term = &slot.term.?;
            if (term.readNonBlocking(buf)) |maybe_len| {
                if (maybe_len) |len| {
                    if (len > 0) return .{ .data = .{ .id = slot.id, .len = len } };
                }
            } else |_| {}
            if (!slot.exit_sent) {
                if (term.pollExit()) |code| {
                    slot.exit_sent = true;
                    return .{ .exit = .{ .id = slot.id, .code = code } };
                }
            }
        }
        return null;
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
        if (rel_cwd.len == 0) return if (self.root_z) |r| r.ptr else null;
        if (std.mem.indexOf(u8, rel_cwd, "..") != null or std.fs.path.isAbsolute(rel_cwd)) {
            return error.InvalidPath;
        }
        const slice = if (self.root_z) |r|
            try std.fmt.bufPrint(buf, "{s}/{s}", .{ r, rel_cwd })
        else
            try std.fmt.bufPrint(buf, "{s}", .{rel_cwd});
        if (slice.len >= buf.len) return error.NameTooLong;
        buf[slice.len] = 0;
        return buf[0..slice.len :0].ptr;
    }
};
