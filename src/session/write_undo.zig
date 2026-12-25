//! Bounded whole-machine checkpoints for debugger edits, owned by History.
const std = @import("std");

const api = @import("api.zig");
const chip = @import("ra8_chip");
const elf = @import("ra8_board").image.elf;
const fork = @import("fork.zig");
const format = @import("history/format.zig");
const harness = @import("harness/harness.zig");
const line = @import("line.zig");
const position_mod = @import("history/position.zig");
const record = @import("history/record.zig");
const state = @import("board/state.zig");

pub const max_snapshot_bytes = format.max_len - record.header_len - 6;
const Position = position_mod.Position;
const Entry = struct { bytes: []u8, position: Position };

pub const Journal = struct {
    pub const capacity = 16;
    allocator: std.mem.Allocator,
    files: *state.Files,
    clean: ?Entry = null,
    entries: std.ArrayList(Entry) = .empty,
    unavailable: ?anyerror = null,
    restoring: bool = false,

    pub fn init(allocator: std.mem.Allocator, files: *state.Files) Journal {
        return .{ .allocator = allocator, .files = files };
    }

    pub fn deinit(self: *Journal) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.entries = .empty;
        if (self.clean) |entry| self.allocator.free(entry.bytes);
        self.clean = null;
    }

    pub fn clear(self: *Journal) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.bytes);
        }
        self.entries.clearRetainingCapacity();
    }

    fn capture(self: *Journal) ![]u8 {
        var writer = std.Io.Writer.Allocating.init(self.allocator);
        defer writer.deinit();
        try self.files.writeTo(&writer.writer);
        if (writer.written().len > max_snapshot_bytes) return error.SnapshotTooLarge;
        return writer.toOwnedSlice();
    }

    /// A load replaces the reset point and all edits, even when its snapshot
    /// cannot be represented. Loading itself retains its existing semantics.
    pub fn loaded(self: *Journal) void {
        self.clear();
        if (self.clean) |entry| self.allocator.free(entry.bytes);
        self.clean = null;
        self.unavailable = null;
        const bytes = self.capture() catch |err| {
            self.unavailable = err;
            return;
        };
        self.clean = .{ .bytes = bytes, .position = self.position() };
    }

    fn position(self: *Journal) Position {
        return if (self.files.session) |session| session.currentPosition() else self.files.edge.saved.at;
    }

    /// Reserve before editing so an allocation failure cannot lose an undo.
    pub fn prepare(self: *Journal) !?[]u8 {
        try self.entries.ensureTotalCapacity(self.allocator, capacity);
        const bytes = self.capture() catch |err| switch (err) {
            error.SecondCoreNotSaved, error.UnsupportedAttachments, error.SnapshotTooLarge => {
                self.clear();
                self.unavailable = err;
                return null;
            },
            else => return err,
        };
        self.unavailable = null;
        return bytes;
    }

    pub fn committed(self: *Journal, bytes: []u8) void {
        if (self.entries.capacity == 0) {
            self.allocator.free(bytes);
            return;
        }
        if (self.entries.items.len == capacity) {
            self.allocator.free(self.entries.orderedRemove(0).bytes);
        }
        self.entries.appendAssumeCapacity(.{ .bytes = bytes, .position = self.position() });
    }

    fn restore(self: *Journal, entry: Entry) !void {
        self.restoring = true;
        defer self.restoring = false;
        if (self.files.session) |session| {
            if (session.fork_router) |router| {
                if (router.graph == null) return error.RecordedHistoryActive;
                try preflightRestore(session, entry.bytes);
                // The child owns its fork point, even when several edits share
                // one scheduler position. The restore record carries them all.
                var target = entry.position;
                target.branch = router.active_line;
                try fork.executeFork(session, .writes, target, .{ .restore = entry.bytes });
                router.cancel();
                return;
            }
            if (session.persistent_recorder != null) return error.RecordedHistoryActive;
        }
        try self.files.readFrom(entry.bytes);
    }

    pub fn undo(self: *Journal) !void {
        if (self.restoring) return error.RestoreActive;
        if (self.unavailable) |err| return err;
        if (self.entries.items.len == 0) return error.NoUndo;
        const entry = self.entries.items[self.entries.items.len - 1];
        try self.restore(entry);
        _ = self.entries.pop();
        self.allocator.free(entry.bytes);
    }

    pub fn reset(self: *Journal) !void {
        if (self.restoring) return error.RestoreActive;
        if (self.unavailable) |err| return err;
        try self.restore(self.clean orelse return error.NoCleanImage);
        self.clear();
    }
};

/// Recovery is whole-machine and only begins while every core is halted.
fn journal(self: *api.Session) !*Journal {
    if (self.replaying) return error.ReplayActive;
    if (self.advancing or self.live.machine.mode != .halted) return error.Running;
    if (self.live.other) |other| if (other.machine.mode != .halted) return error.Running;
    const history = self.history orelse return error.NoHistory;
    return &history.edits;
}

pub fn undoWrite(self: *api.Session) anyerror!void {
    try (try journal(self)).undo();
    recovered(self);
}

pub fn resetImage(self: *api.Session) anyerror!void {
    try (try journal(self)).reset();
    recovered(self);
}

/// Replayed writes do not become new user edits. Forked live edits do.
pub fn prepare(self: *api.Session) !?[]u8 {
    if (self.replaying) return null;
    const history = self.history orelse return null;
    return history.edits.prepare();
}

pub fn finish(self: *api.Session, bytes: ?[]u8, succeeded: bool) void {
    const owned = bytes orelse return;
    const edits = &self.history.?.edits;
    if (succeeded) edits.committed(owned) else edits.allocator.free(owned);
}

pub fn loaded(self: *api.Session) void {
    if (self.replaying) return;
    if (self.history) |history| history.edits.loaded();
}

/// Reject a payload beyond the existing log frame cap before making a branch.
pub fn preflightRestore(self: *api.Session, bytes: []const u8) !void {
    if (bytes.len > max_snapshot_bytes) return error.SnapshotTooLarge;
    const history = self.history orelse return error.NoHistory;
    try history.files.single();
}

/// A restore intervention is replayable guest state, with its grid stamped
/// onto the line replay is following rather than the snapshot's source line.
pub fn applyRestore(self: *api.Session, bytes: []const u8) !void {
    try preflightRestore(self, bytes);
    const history = self.history.?;
    try history.files.readFrom(bytes);
    line.stampLine(self);
}

fn recovered(self: *api.Session) void {
    for ([_]api.Core{ .cpu0, .cpu1 }) |core| {
        if (self.hasCore(core)) self.publish(.{ .core = core, .kind = .rewound });
    }
    const board = self.history.?.files.board;
    for (&self.event_sources.led_on, 0..) |*on, index| {
        on.* = board.pins.ledLevel(index) == 1;
        self.publish(.{
            .core = .cpu0,
            .kind = .led_changed,
            .payload = .{ .led = .{ .index = @intCast(index), .level = on.* } },
        });
    }
}

fn minimalElf() [0x2000]u8 {
    var bytes: [0x2000]u8 align(@alignOf(elf.Header)) = @splat(0);
    const mram = chip.core.memmap.mram_base;
    const sram = chip.core.memmap.sram_base;
    const hdr: *elf.Header = @ptrCast(@alignCast(&bytes));
    hdr.* = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = 40,
        .e_version = 1,
        .e_entry = mram + 0x41,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const ph: *elf.ProgramHeader = @ptrCast(@alignCast(bytes[@sizeOf(elf.Header)..]));
    ph.* = .{
        .p_type = 1,
        .p_offset = 0x1000,
        .p_vaddr = mram,
        .p_paddr = mram,
        .p_filesz = 0x100,
        .p_memsz = 0x100,
        .p_flags = 5,
        .p_align = 4,
    };
    std.mem.writeInt(u32, bytes[0x1000..0x1004], sram + 0x800, .little);
    std.mem.writeInt(u32, bytes[0x1004..0x1008], mram + 0x41, .little);
    std.mem.writeInt(u16, bytes[0x1040..0x1042], 0xE7FE, .little);
    return bytes;
}

fn openTestHarness() !harness.Harness {
    const img = minimalElf();
    return harness.open(std.testing.allocator, std.testing.io, .{ .elf_bytes = &img, .history_frames = 4 });
}

test "write_undo restores register edits LIFO and resets back to clean image" {
    var h = try openTestHarness();
    defer h.deinit();
    const s = h.session();
    const base_r0 = try s.register(.cpu0, .r0);
    loaded(s);

    const p1 = try prepare(s);
    try s.setRegister(.cpu0, .r0, 0x1111_2222);
    finish(s, p1, true);

    const p2 = try prepare(s);
    try s.setRegister(.cpu0, .r0, 0x3333_4444);
    finish(s, p2, true);

    try undoWrite(s);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), try s.register(.cpu0, .r0));
    try resetImage(s);
    try std.testing.expectEqual(base_r0, try s.register(.cpu0, .r0));
    try std.testing.expectError(error.NoUndo, undoWrite(s));
}

test "write_undo bounds ring capacity, frees aborted edits, and guards reentrancy" {
    var h = try openTestHarness();
    defer h.deinit();
    const s = h.session();
    const edits = &s.history.?.edits;

    var bare = Journal.init(std.testing.allocator, edits.files);
    try std.testing.expectError(error.NoCleanImage, bare.reset());
    bare.committed(try std.testing.allocator.dupe(u8, "drop"));
    bare.deinit();
    bare.deinit();
    loaded(s);
    finish(s, try prepare(s), false);
    try std.testing.expectEqual(@as(usize, 0), edits.entries.items.len);

    for (0..Journal.capacity + 3) |i| {
        const snap = try prepare(s);
        try s.setRegister(.cpu0, .r0, @intCast(i + 1));
        finish(s, snap, true);
    }
    try std.testing.expectEqual(Journal.capacity, edits.entries.items.len);

    edits.restoring = true;
    try std.testing.expectError(error.RestoreActive, edits.undo());
    try std.testing.expectError(error.RestoreActive, edits.reset());
    edits.restoring = false;

    s.replaying = true;
    try std.testing.expectEqual(@as(?[]u8, null), try prepare(s));
    try std.testing.expectError(error.ReplayActive, undoWrite(s));
    s.replaying = false;

    s.advancing = true;
    try std.testing.expectError(error.Running, resetImage(s));
    s.advancing = false;

    var dummy: [1]u8 = .{0};
    try preflightRestore(s, &dummy);
    edits.unavailable = error.SnapshotTooLarge;
    try std.testing.expectError(error.SnapshotTooLarge, edits.undo());
    try std.testing.expectError(error.SnapshotTooLarge, edits.reset());
    edits.unavailable = null;
}
