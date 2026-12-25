//! Recorded C6 host traffic for `--net-record` and `--net-replay` (RA8EMU-560).
//! One file per host connection or DNS question. Each file is a run of
//! records: a direction byte, a u32 little-endian length, then the bytes.
const std = @import("std");

const store_file = @import("store.zig");

pub const Store = store_file.Store;
pub const Handle = store_file.Handle;

pub const Mode = enum { live, record, replay };
pub const Proto = enum { tcp, udp };

/// `--net-record DIR` or `--net-replay DIR` from the command line.
pub const Spec = struct { dir: []const u8, mode: Mode };
pub const Dir = enum(u8) { guest = '>', host = '<', closed = '.' };

/// A host endpoint; the n-th connection to it gets the n-th tape.
pub const Key = struct { proto: Proto, ip: [4]u8, port: u16 };

pub const key_capacity: usize = 64;
const header_len: usize = 5;
const file_max: usize = 64 * 1024 * 1024;

pub const Record = struct { dir: Dir, bytes: []const u8 };

/// Where a run's tapes live and which way they go. `misses` counts every
/// replay request with no recording; a run with misses must fail.
pub const Tape = struct {
    mode: Mode = .live,
    store: ?Store = null,
    keys: [key_capacity]Key = undefined,
    counts: [key_capacity]u32 = undefined,
    key_len: usize = 0,
    misses: std.atomic.Value(u32) = .init(0),

    /// A recording or replay over `store`, which the application fills
    /// from its host files (RA8EMU-1020).
    pub fn init(mode: Mode, store: Store) Tape {
        return .{ .mode = mode, .store = store };
    }

    pub fn deinit(self: *Tape) void {
        if (self.store) |store| store.release(store.root);
        self.store = null;
    }

    pub fn missed(self: *const Tape) u32 {
        return self.misses.load(.acquire);
    }

    /// Starts the next recording for `key`.
    pub fn create(self: *Tape, key: Key) !Writer {
        const store = self.store orelse return error.NoTapeStore;
        var buf: [64]u8 = undefined;
        const name = try self.nextName(&buf, key);
        return .{ .store = store, .file = try store.create(store.root, name) };
    }

    /// Loads the next recording for `key`; a missing one is a miss.
    pub fn load(self: *Tape, key: Key) !Reader {
        const store = self.store orelse return error.NoTapeStore;
        var buf: [64]u8 = undefined;
        const name = try self.nextName(&buf, key);
        const data = store.readAlloc(store.root, name, std.heap.page_allocator, file_max) catch |err| {
            self.miss("no recording for {s}", .{name});
            return err;
        };
        return .{ .data = data };
    }

    /// Saves one DNS answer under its question (the bytes after the id).
    pub fn storeDns(self: *Tape, request: []const u8, answer: []const u8) void {
        if (request.len < 2) return;
        const store = self.store orelse return;
        var buf: [64]u8 = undefined;
        const file = store.create(store.root, dnsName(&buf, request)) catch |err| return warnWrite(err);
        defer store.close(file);
        store.append(file, answer) catch |err| warnWrite(err);
    }

    /// The recorded answer to `request`, its id patched to match; null is a miss.
    pub fn loadDns(self: *Tape, request: []const u8, out: []u8) ?[]const u8 {
        if (request.len < 2) return null;
        const store = self.store orelse return null;
        var buf: [64]u8 = undefined;
        const name = dnsName(&buf, request);
        const answer = store.readInto(store.root, name, out) catch {
            self.miss("no recording for {s}", .{name});
            return null;
        };
        if (answer.len < 2) return null;
        @memcpy(out[0..2], request[0..2]);
        return answer;
    }

    /// Counts a replay failure and says why; the run must then fail.
    pub fn miss(self: *Tape, comptime why: []const u8, args: anytype) void {
        _ = self.misses.fetchAdd(1, .acq_rel);
        std.log.warn("net-replay: " ++ why, args);
    }

    fn nextName(self: *Tape, buf: []u8, key: Key) ![]const u8 {
        const n = try self.bump(key);
        const ip = key.ip;
        return std.fmt.bufPrint(
            buf,
            "{s}-{d}.{d}.{d}.{d}-{d}-{d}.tape",
            .{ @tagName(key.proto), ip[0], ip[1], ip[2], ip[3], key.port, n },
        );
    }

    fn bump(self: *Tape, key: Key) !u32 {
        for (self.keys[0..self.key_len], 0..) |seen, index| {
            if (!std.meta.eql(seen, key)) continue;
            const next = std.math.add(u32, self.counts[index], 1) catch return error.TooManyEndpoints;
            self.counts[index] = next;
            return next - 1;
        }
        if (self.key_len == key_capacity) return error.TooManyEndpoints;
        self.keys[self.key_len] = key;
        self.counts[self.key_len] = 1;
        self.key_len += 1;
        return 0;
    }
};

fn dnsName(buf: *[64]u8, request: []const u8) []const u8 {
    const hex = "0123456789abcdef";
    const body = if (request.len > 2) request[2..] else request;
    const hash = std.hash.Wyhash.hash(0, body);
    @memcpy(buf[0..4], "dns-");
    for (0..16) |index| {
        const shift: u6 = @intCast((15 - index) * 4);
        buf[4 + index] = hex[@as(usize, @intCast((hash >> shift) & 0xF))];
    }
    @memcpy(buf[20..25], ".tape");
    return buf[0..25];
}

fn warnWrite(err: anyerror) void {
    std.log.warn("net-record: {s}", .{@errorName(err)});
}

/// Appends records to one connection's tape.
pub const Writer = struct {
    store: Store,
    file: Handle,

    pub fn put(self: *Writer, dir: Dir, bytes: []const u8) void {
        if ((bytes.len == 0 and dir != .closed) or bytes.len > std.math.maxInt(u32)) return;
        var head: [header_len]u8 = undefined;
        head[0] = @backingInt(dir);
        std.mem.writeInt(u32, head[1..5], @intCast(bytes.len), .little);
        self.store.append(self.file, &head) catch |err| return warnWrite(err);
        self.store.append(self.file, bytes) catch |err| warnWrite(err);
    }

    pub fn close(self: *Writer) void {
        self.store.close(self.file);
    }
};

/// Walks one connection's tape: guest bytes are checked, host bytes handed out.
pub const Reader = struct {
    data: []u8,
    at: usize = 0,
    used: usize = 0,

    pub fn deinit(self: *Reader) void {
        std.heap.page_allocator.free(self.data);
    }

    /// The unconsumed part of the current record, null at the end.
    pub fn current(self: *const Reader) ?Record {
        if (self.at > self.data.len or self.data.len - self.at < header_len) return null;
        const start = self.at + header_len;
        const len = std.mem.readInt(u32, self.data[self.at + 1 ..][0..4], .little);
        if (len > self.data.len - start or self.used > len) return null;
        const dir = std.enums.fromInt(Dir, self.data[self.at]) orelse return null;
        return .{ .dir = dir, .bytes = self.data[start + self.used .. start + len] };
    }

    /// True when `sent` is exactly what the guest sent next when recording.
    pub fn expect(self: *Reader, sent: []const u8) bool {
        var rest = sent;
        while (rest.len != 0) {
            const record = self.current() orelse return false;
            if (record.dir != .guest) return false;
            const n = @min(rest.len, record.bytes.len);
            if (!std.mem.eql(u8, rest[0..n], record.bytes[0..n])) return false;
            self.advance(n);
            rest = rest[n..];
        }
        return true;
    }

    /// Copies the next recorded host bytes into `out`; 0 when none are due.
    pub fn take(self: *Reader, out: []u8) usize {
        const record = self.current() orelse return 0;
        if (record.dir != .host) return 0;
        const n = @min(out.len, record.bytes.len);
        @memcpy(out[0..n], record.bytes[0..n]);
        self.advance(n);
        return n;
    }

    /// True once the host's close is next or the tape has ended.
    pub fn closed(self: *const Reader) bool {
        const record = self.current() orelse return true;
        return record.dir == .closed;
    }

    fn advance(self: *Reader, n: usize) void {
        const record = self.current().?;
        if (n < record.bytes.len) {
            self.used += n;
            return;
        }
        const len = std.mem.readInt(u32, self.data[self.at + 1 ..][0..4], .little);
        self.at += header_len + len;
        self.used = 0;
    }
};

const MemStore = struct {
    pub const File = struct {
        name: [64]u8 = @splat(0),
        name_len: usize = 0,
        data: [256]u8 = @splat(0),
        len: usize = 0,
    };
    pub const Root = struct { files: [8]File = @splat(.{}), count: usize = 0, released: usize = 0 };

    pub fn create(root: *Root, name: []const u8) !*File {
        for (root.files[0..root.count]) |*f| {
            if (std.mem.eql(u8, f.name[0..f.name_len], name)) {
                f.len = 0;
                return f;
            }
        }
        if (root.count >= root.files.len) return error.NoSpaceLeft;
        const slot = &root.files[root.count];
        root.count += 1;
        @memcpy(slot.name[0..name.len], name);
        slot.name_len = name.len;
        slot.len = 0;
        return slot;
    }

    pub fn append(file: *File, bytes: []const u8) !void {
        if (bytes.len > file.data.len - file.len) return error.NoSpaceLeft;
        @memcpy(file.data[file.len..][0..bytes.len], bytes);
        file.len += bytes.len;
    }

    pub fn close(_: *File) void {}

    fn find(root: *Root, name: []const u8) !*const File {
        for (root.files[0..root.count]) |*f| {
            if (std.mem.eql(u8, f.name[0..f.name_len], name)) return f;
        }
        return error.FileNotFound;
    }

    pub fn readAlloc(root: *Root, name: []const u8, allocator: std.mem.Allocator, max: usize) ![]u8 {
        const f = try find(root, name);
        if (f.len > max) return error.FileTooBig;
        return allocator.dupe(u8, f.data[0..f.len]);
    }

    pub fn readInto(root: *Root, name: []const u8, out: []u8) ![]u8 {
        const f = try find(root, name);
        if (f.len > out.len) return error.NoSpaceLeft;
        @memcpy(out[0..f.len], f.data[0..f.len]);
        return out[0..f.len];
    }

    pub fn release(root: *Root) void {
        root.released += 1;
    }
};

test "tape records and replays chunked guest/host traffic and close markers" {
    var root: MemStore.Root = .{};
    const key = Key{ .proto = .tcp, .ip = .{ 198, 51, 100, 10 }, .port = 8080 };
    var rec = Tape.init(.record, Store.of(MemStore, &root));
    var writer = try rec.create(key);
    writer.put(.guest, "");
    writer.put(.guest, "hello!");
    writer.put(.host, "world");
    writer.put(.closed, "");
    writer.close();

    var play = Tape.init(.replay, Store.of(MemStore, &root));
    defer play.deinit();
    var reader = try play.load(key);
    defer reader.deinit();
    try std.testing.expect(reader.expect("hel"));
    try std.testing.expect(reader.expect("lo!"));
    try std.testing.expect(!reader.expect("extra"));
    var out: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), reader.take(&out));
    try std.testing.expectEqualStrings("wor", &out);
    try std.testing.expectEqual(@as(usize, 2), reader.take(&out));
    try std.testing.expectEqualStrings("ld", out[0..2]);
    try std.testing.expect(reader.closed());
    try std.testing.expectEqual(@as(u32, 0), play.missed());
}

test "tape DNS replay patches transaction id and counts missing tapes" {
    var root: MemStore.Root = .{};
    var rec = Tape.init(.record, Store.of(MemStore, &root));
    rec.storeDns(&.{ 0x12, 0x34, 'q', '1' }, &.{ 0x12, 0x34, 0x81, 0x80 });
    rec.storeDns(&.{0x12}, &.{ 0x12, 0x34 });
    var play = Tape.init(.replay, Store.of(MemStore, &root));
    defer play.deinit();
    var out: [16]u8 = undefined;
    const ans = play.loadDns(&.{ 0xAB, 0xCD, 'q', '1' }, &out).?;
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD, 0x81, 0x80 }, ans);
    try std.testing.expect(play.loadDns(&.{0x01}, &out) == null);
    try std.testing.expect(play.loadDns(&.{ 0x01, 0x02, 'z' }, &out) == null);
    try std.testing.expectEqual(@as(u32, 1), play.missed());
    const missing = Key{ .proto = .udp, .ip = .{ 203, 0, 113, 5 }, .port = 53 };
    try std.testing.expectError(error.FileNotFound, play.load(missing));
    try std.testing.expectEqual(@as(u32, 2), play.missed());
}

test "tape guards storeless mode, endpoint capacity, and corrupt reader headers" {
    var live: Tape = .{};
    const key = Key{ .proto = .udp, .ip = .{ 198, 51, 100, 1 }, .port = 53 };
    try std.testing.expectError(error.NoTapeStore, live.create(key));
    try std.testing.expectError(error.NoTapeStore, live.load(key));
    try std.testing.expect(live.loadDns(&.{ 1, 2, 3 }, &.{}) == null);

    var root: MemStore.Root = .{};
    var capped = Tape.init(.record, Store.of(MemStore, &root));
    for (0..key_capacity) |i| {
        const k = Key{ .proto = .udp, .ip = .{ 198, 51, 100, 2 }, .port = @intCast(1000 + i) };
        _ = try capped.bump(k);
    }
    try std.testing.expectError(
        error.TooManyEndpoints,
        capped.bump(.{ .proto = .udp, .ip = .{ 198, 51, 100, 2 }, .port = 9999 }),
    );
    capped.counts[0] = std.math.maxInt(u32);
    try std.testing.expectError(
        error.TooManyEndpoints,
        capped.bump(.{ .proto = .udp, .ip = .{ 198, 51, 100, 2 }, .port = 1000 }),
    );

    var overflow_hdr = [_]u8{ '>', 0xFF, 0xFF, 0xFF, 0xFF, 'x' };
    var r_over = Reader{ .data = &overflow_hdr };
    try std.testing.expect(r_over.current() == null);
    var bad_dir = [_]u8{ '?', 1, 0, 0, 0, 'x' };
    var r_bad = Reader{ .data = &bad_dir };
    try std.testing.expect(r_bad.current() == null);
    var valid_rec = [_]u8{ '>', 1, 0, 0, 0, 'x' };
    var r_used = Reader{ .data = &valid_rec, .used = 2 };
    try std.testing.expect(r_used.current() == null);
}
