//! A recorded history and a rebuilt ELF for the regression replay tests: a
//! kept session of the blink fixture with a checkpoint every round, and a
//! copy of that fixture with one instruction's immediate patched, written
//! to a temporary directory.
const std = @import("std");
const ra8 = @import("ra8");

const history = ra8.host.history;

pub const image = "tests/fixtures/gpio/blink.elf";
pub const dual_image = "tests/fixtures/trustzone/cpu1_pingpong_ipc.elf";
pub const dual_second = @embedFile("../../fixtures/trustzone/cpu1_pingpong_ipc_cpu1.elf");

// Blink uses on-chip memory only. Keep unused external memory small while
// retaining every configured byte in the unmodified snapshot/digest path.
// Explicit profiles and actual dual-core fixtures retain their own geometry.
pub const small_profile =
    \\version=1
    \\ospi=size:1048576,width:8,clock_hz:166666667,latency_cycles:8,burst:incrementing16
    \\sdram=size:1048576,width:32,clock_hz:133000000,latency_cycles:3,burst:incrementing16
    \\memory_window_cycles=1000000
    \\led=P600,0x001F,LED1 BLUE
    \\led=P303,0x07E0,LED2 GREEN
    \\led=PA07,0xF800,LED3 RED
    \\switch=P009,SW1
    \\switch=P008,SW2
    \\panel=ek_ra8d2
    \\companion=c6@uart:sci2
;

/// The second byte of the literal that holds the counter's address, 0x22000100.
const patched_at: usize = 0x135;

pub const Recorded = struct {
    temp: std.testing.TmpDir,
    root: [:0]u8,
    name: [64]u8 = undefined,
    len: usize = 0,
    base: history.base.Base,

    pub fn open(gpa: std.mem.Allocator, runs: usize) !*Recorded {
        return openProfile(gpa, runs, small_profile);
    }

    pub fn openProfile(gpa: std.mem.Allocator, runs: usize, profile: ?[]const u8) !*Recorded {
        return openImages(gpa, runs, profile, image, null);
    }

    pub fn openDual(gpa: std.mem.Allocator, runs: usize) !*Recorded {
        return openImages(gpa, runs, null, dual_image, dual_second);
    }

    fn openImages(gpa: std.mem.Allocator, runs: usize, profile: ?[]const u8, first: []const u8, second: ?[]const u8) !*Recorded {
        return openStartup(gpa, runs, profile, first, second, .{});
    }

    pub fn openStartup(gpa: std.mem.Allocator, runs: usize, profile: ?[]const u8, first: []const u8, second: ?[]const u8, startup: ra8.rpc.served_setup.Startup) !*Recorded {
        const self = try gpa.create(Recorded);
        errdefer gpa.destroy(self);
        self.temp = std.testing.tmpDir(.{});
        errdefer self.temp.cleanup();
        self.root = try self.temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(self.root);
        {
            var served: ra8.rpc.served_setup.Served = undefined;
            try served.openInputs(gpa, std.testing.io, first, profile, .{ .root = self.root, .checkpoint_every = 1, .kept = true }, if (second) |bytes| .{ .bytes = bytes } else null, startup);
            defer served.deinit();
            const session = served.owner.session();
            try session.setRunBudget(.cpu0, 40_000);
            _ = try session.run(.cpu0, .run);
            for (1..runs) |_| _ = try session.run(.cpu0, .cont);
            if (second != null) {
                try std.testing.expect(served.owner.primaryCpu().slots > 0);
                try std.testing.expect(served.second.?.cpu().slots > 0);
                try std.testing.expect(served.owner.primaryCpu().retired > 0);
                try std.testing.expect(served.second.?.cpu().retired > 0);
                try std.testing.expect(session.persistent_recorder != null);
                try std.testing.expect(!served.history.?.detached);
            }
        }
        self.base = try history.base.Base.existing(gpa, std.testing.io, self.root, .cache);
        errdefer self.base.close();
        var entries = try history.catalog.Iterator.init(&self.base);
        while (try entries.next()) |entry| {
            if (entry.kind != .session) continue;
            @memcpy(self.name[0..entry.name.len], entry.name);
            self.len = entry.name.len;
            return self;
        }
        return error.NoSession;
    }

    pub fn close(self: *Recorded, gpa: std.mem.Allocator) void {
        self.base.close();
        gpa.free(self.root);
        self.temp.cleanup();
        gpa.destroy(self);
    }

    pub fn sessionName(self: *const Recorded) []const u8 {
        return self.name[0..self.len];
    }

    pub fn rootBytes(self: *const Recorded, gpa: std.mem.Allocator) ![]u8 {
        const dir = try self.base.dir.openDir(std.testing.io, self.sessionName(), .{});
        defer dir.close(std.testing.io);
        return dir.readFileAlloc(std.testing.io, "root.bin", gpa, .unlimited);
    }

    pub fn writeRoot(self: *const Recorded, value: ra8.session.history_root.Root) !void {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try ra8.session.history_root.encode(&value, &out.writer);
        try self.writeFile("root.bin", out.written());
    }

    pub fn writeFile(self: *const Recorded, path: []const u8, bytes: []const u8) !void {
        const dir = try self.base.dir.openDir(std.testing.io, self.sessionName(), .{});
        defer dir.close(std.testing.io);
        try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// A single checkpoint record for rejection tests, with no live source.
    pub fn checkpointLog(self: *const Recorded, at: ra8.session.history_position.Position, snapshot: ?[]const u8) !void {
        var object: [16]u8 = @splat(0);
        if (snapshot) |bytes| {
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
            object = hash[0..16].*;
            var name: [40]u8 = undefined;
            const hex = std.fmt.bytesToHex(object, .lower);
            try self.writeFile(try std.fmt.bufPrint(&name, "objects/{s}", .{hex}), bytes);
        }
        var payload: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer payload.deinit();
        try ra8.session.history_record.encodeCheckpoint(&payload.writer, .{ .position = at, .seq = 0 }, .{ .id = 0, .object = object });
        var log: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer log.deinit();
        try ra8.session.history_format.encode(&log.writer, @backingInt(ra8.session.history_record.Kind.checkpoint), payload.written());
        try self.writeFile("log/events-0", log.written());
    }
};

/// Writes the fixture with the counter's address patched to
/// 0x22000200, as `name` in `dir`, and answers its absolute path.
pub fn patched(gpa: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![:0]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, image, gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    bytes[patched_at] += 1;
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    return dir.realPathFileAlloc(std.testing.io, name, gpa);
}

/// A digest of every file in the tree under `dir`: names and contents.
pub fn hashTree(gpa: std.mem.Allocator, dir: std.Io.Dir) ![32]u8 {
    var hasher = std.crypto.hash.Blake3.init(.{});
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.path));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    for (names.items) |path| {
        const bytes = try dir.readFileAlloc(std.testing.io, path, gpa, .unlimited);
        defer gpa.free(bytes);
        hasher.update(path);
        hasher.update(std.mem.asBytes(&bytes.len));
        hasher.update(bytes);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

test "the single-core recording retains its explicit small profile" {
    const recorded = try rig.Recorded.open(test_gpa, 1);
    defer recorded.close(test_gpa);
    const bytes = try recorded.rootBytes(test_gpa);
    defer test_gpa.free(bytes);
    const root = try ra8.session.history_root.decode(bytes);
    try std.testing.expectEqualStrings(rig.small_profile, root.board_profile);
}

test "the replay fixture image fits its configured memory" {
    var opened = try ra8.session.harness.open(test_gpa, std.testing.io, .{ .elf_path = rig.image, .board_profile = rig.small_profile, .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops) });
    defer opened.deinit();
    try std.testing.expectEqual(@as(u32, 1 << 20), opened.state.profile.memory.ospi.size);
    try std.testing.expectEqual(@as(u32, 1 << 20), opened.state.profile.memory.sdram.size);
    const store = &opened.state.cpu0.store.?;
    const parsed_image = try ra8.board.image.load.read(opened.state.image);
    try std.testing.expect(parsed_image.count > 0);
    for (parsed_image.maps.items()) |range| try std.testing.expect(store.span(range.base, range.size()) != null);
    for (parsed_image.segments[0..parsed_image.count]) |segment| {
        try std.testing.expectEqualSlices(u8, segment.bytes, store.span(segment.paddr, segment.bytes.len).?);
    }
}

test "the small replay profile changes only external memory sizes" {
    const profile = ra8.board.profile;
    var expected = try profile.parse(profile.ek_ra8d2);
    expected.memory.ospi.size = 1 << 20;
    expected.memory.sdram.size = 1 << 20;
    const actual = try profile.parse(rig.small_profile);
    try std.testing.expectEqualDeep(expected.memory, actual.memory);
    try std.testing.expectEqualDeep(expected.fits[0..expected.count], actual.fits[0..actual.count]);
    try std.testing.expectEqualDeep(expected.leds[0..expected.led_count], actual.leds[0..actual.led_count]);
    try std.testing.expectEqualDeep(expected.switches[0..expected.switch_count], actual.switches[0..actual.switch_count]);
    try std.testing.expectEqualDeep(expected.panel, actual.panel);
}

test "replay fixture snapshots cover external memory endpoints and CPU and board state" {
    var opened = try ra8.session.harness.open(test_gpa, std.testing.io, .{ .elf_path = rig.image, .board_profile = rig.small_profile, .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops) });
    defer opened.deinit();
    const base = try testSnapshot(&opened);
    defer test_gpa.free(base);
    const before = digest(base);
    const memory = opened.state.profile.memory;
    const addresses = [_]u32{
        memmap.sdram_base,
        memmap.sdram_base + memory.sdram.size - 1,
        0x8000_0000,
        0x8000_0000 + memory.ospi.size - 1,
    };
    for (addresses) |address| {
        try opened.guest().write(address, &.{0x5a});
        try expectChanged(&opened, before);
        try restoreExact(&opened, base);
    }
    opened.primaryCpu().regs.low[3] ^= 1;
    try expectChanged(&opened, before);
    try restoreExact(&opened, base);
    opened.state.board.time.base.cycles += 1;
    try expectChanged(&opened, before);
    try restoreExact(&opened, base);
}

fn testSnapshot(opened: *Harness) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(test_gpa);
    defer out.deinit();
    try opened.state.files.writeTo(&out.writer);
    return test_gpa.dupe(u8, out.written());
}

fn digest(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &hash, .{});
    return hash;
}

fn expectChanged(opened: *Harness, before: [32]u8) !void {
    const bytes = try testSnapshot(opened);
    defer test_gpa.free(bytes);
    try std.testing.expect(!std.mem.eql(u8, &before, &digest(bytes)));
}

fn restoreExact(opened: *Harness, base: []const u8) !void {
    try opened.state.files.readFrom(base);
    const restored = try testSnapshot(opened);
    defer test_gpa.free(restored);
    try std.testing.expectEqualSlices(u8, base, restored);
}

const rig = @This();
const Harness = ra8.session.harness.Harness;
const test_gpa = std.testing.allocator;
const memmap = ra8.chip.core.memmap;
