//! Immutable provenance of a root-level lease. Liveness remains its OS lock.
const std = @import("std");

const f = @import("test_fixture.zig");
const lock = @import("lock.zig");
const machine = @import("machine.zig");
const metadata = @import("metadata.zig");
const name = @import("name.zig");

pub const max_bytes = 16384;
pub const Record = struct {
    version: u32,
    id: name.Id,
    nonce: name.Id,
    host: []const u8,
    root_path: []const u8,
    root_inode: u64,
};

pub fn write(io: std.Io, root: std.Io.Dir, held: std.Io.File, id: []const u8) !void {
    var host: [machine.limits.host]u8 = undefined;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const local = machine.hostName(&host);
    if (std.mem.eql(u8, local, machine.unknown)) return error.UnknownHost;
    const length = try root.realPath(io, &path);
    const record: Record = .{
        .version = 1,
        .id = try name.id(id),
        .nonce = name.newId(io),
        .host = local,
        .root_path = path[0..length],
        .root_inode = @intCast((try root.stat(io)).inode),
    };
    const text = try std.json.Stringify.valueAlloc(std.heap.page_allocator, record, .{});
    defer std.heap.page_allocator.free(text);
    if (text.len > max_bytes) return error.BadLease;
    try metadata.ordinary(try held.stat(io));
    try held.writeStreamingAll(io, text);
    try held.sync(io);
}

fn validateRecord(io: std.Io, root: std.Io.Dir, held: std.Io.File, id: []const u8) !name.Id {
    const stat = try held.stat(io);
    try metadata.ordinary(stat);
    if (stat.size == 0 or stat.size > max_bytes) return error.BadLease;
    var bytes: [max_bytes]u8 = undefined;
    const count = try held.readPositionalAll(io, bytes[0..@intCast(stat.size)], 0);
    if (count != stat.size) return error.BadLease;
    const parsed = std.json.parseFromSlice(Record, std.heap.page_allocator, bytes[0..count], .{}) catch
        return error.BadLease;
    defer parsed.deinit();
    const record = parsed.value;
    if (record.version != 1 or !name.isId(&record.nonce) or !std.mem.eql(u8, &record.id, id)) return error.BadLease;
    var host: [machine.limits.host]u8 = undefined;
    const local = machine.hostName(&host);
    if (std.mem.eql(u8, local, machine.unknown) or !std.mem.eql(u8, local, record.host)) return error.OtherHost;
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const length = try root.realPath(io, &path);
    if (!std.mem.eql(u8, path[0..length], record.root_path) or
        record.root_inode != (try root.stat(io)).inode) return error.BadLease;
    return record.nonce;
}

pub fn validate(io: std.Io, root: std.Io.Dir, held: std.Io.File, id: []const u8) !void {
    _ = try validateRecord(io, root, held, id);
}

pub fn nonce(io: std.Io, root: std.Io.Dir, id: []const u8) !name.Id {
    var leaf: name.Buffer = undefined;
    const held = try metadata.open(io, root, name.lease(&leaf, id), .read_only);
    defer held.close(io);
    return validateRecord(io, root, held, id);
}

const lease = @This();

test "host lease provenance rejects a copied claim at another root" {
    var fixture = try f.Fixture.init();
    defer fixture.deinit();
    const id: name.Id = @splat('a');
    const held = try lock.create(f.io, fixture.cache.dir, &id);
    var leaf: name.Buffer = undefined;
    const name_val = name.lease(&leaf, &id);
    const before = (try held.stat(f.io)).inode;
    try lease.validate(f.io, fixture.cache.dir, held, &id);
    var bytes: [lease.max_bytes]u8 = undefined;
    const count = try held.readPositionalAll(f.io, &bytes, 0);
    held.close(f.io);
    try fixture.kept.dir.writeFile(f.io, .{ .sub_path = name_val, .data = bytes[0..count] });
    try std.testing.expectError(error.Unmarked, lock.take(f.io, fixture.kept.dir, &id));
    try std.testing.expectEqual(before, (try fixture.cache.dir.statFile(f.io, name_val, .{})).inode);
    const resumed = (try lock.take(f.io, fixture.cache.dir, &id)) orelse return error.TestUnexpectedResult;
    try lock.retire(f.io, fixture.cache.dir, &id, resumed);
}
test "host lease malformed and linked claims remain protected" {
    var fixture = try f.Fixture.init();
    defer fixture.deinit();
    const id: name.Id = @splat('b');
    var leaf: name.Buffer = undefined;
    const name_val = name.lease(&leaf, &id);
    try fixture.cache.dir.writeFile(f.io, .{ .sub_path = name_val, .data = "" });
    try std.testing.expectError(error.Unmarked, lock.take(f.io, fixture.cache.dir, &id));
    try fixture.cache.recover();
    try fixture.cache.dir.access(f.io, name_val, .{});
    try fixture.cache.dir.deleteFile(f.io, name_val);
    try fixture.tmp.dir.writeFile(f.io, .{ .sub_path = "sentinel", .data = "unchanged" });
    try fixture.hardLink("sentinel", fixture.cache.dir, name_val);
    try std.testing.expectError(error.Unmarked, lock.take(f.io, fixture.cache.dir, &id));
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqualStrings("unchanged", try fixture.tmp.dir.readFile(f.io, "sentinel", &bytes));
}

test "host lease nonce reads validated record once and rejects bad lease" {
    var fixture = try f.Fixture.init();
    defer fixture.deinit();
    const id: name.Id = @splat('c');
    const held = try lock.create(f.io, fixture.cache.dir, &id);
    const got = try lease.nonce(f.io, fixture.cache.dir, &id);
    try std.testing.expect(name.isId(&got));
    const other_id: name.Id = @splat('d');
    try std.testing.expectError(error.BadLease, lease.validate(f.io, fixture.cache.dir, held, &other_id));
    try lock.retire(f.io, fixture.cache.dir, &id, held);

    var leaf: name.Buffer = undefined;
    const bad_name = name.lease(&leaf, &other_id);
    try fixture.cache.dir.writeFile(f.io, .{ .sub_path = bad_name, .data = "{not-json" });
    try std.testing.expectError(error.BadLease, lease.nonce(f.io, fixture.cache.dir, &other_id));
}
