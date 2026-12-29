//! VFAT LFN + 8.3 directory scanner, entry writer, and recursive directory
//! walker (`ra8.components.sd_card.fat_dir`, RA8EMU-1607).
const std = @import("std");

const fat_bpb = @import("fat_bpb.zig");
const sd_dirent = @import("dirent.zig");
const sd_image = @import("image.zig");

pub const SectorStore = fat_bpb.SectorStore;
pub const Fat32Bpb = fat_bpb.Fat32Bpb;
pub const FatCache = fat_bpb.FatCache;

pub const SdListItem = struct {
    path: []u8,
    size: u32,
    is_dir: bool,
};

pub const DirEntryView = struct {
    short_lba: u32,
    short_off: usize,
    first_cluster: u32,
    file_size: u32,
    is_dir: bool,
    raw_short: [11]u8,
    name: []const u8,
};

pub const FoundDirEntry = struct {
    short_lba: u32,
    short_off: usize,
    first_cluster: u32,
    is_dir: bool,
};

const LfnAccum = struct {
    slots: [20][13]u8 = undefined,
    valid: [20]bool = @splat(false),
    max: usize = 0,

    fn reset(self: *LfnAccum) void {
        self.max = 0;
        self.valid = @splat(false);
    }

    fn feed(self: *LfnAccum, entry: []const u8) void {
        const seq: usize = entry[0] & 0x1F;
        if (seq < 1 or seq > 20) return;
        if ((entry[0] & 0x40) != 0) {
            self.valid = @splat(false);
            self.max = seq;
        }
        const offs = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
        for (offs, 0..) |uoff, ci| {
            const u = std.mem.readInt(u16, entry[uoff..][0..2], .little);
            self.slots[seq - 1][ci] = if (u == 0 or u == 0xFFFF) 0 else if (u < 0x80) @intCast(u) else '_';
        }
        self.valid[seq - 1] = true;
    }

    fn assemble(self: *const LfnAccum, out: *[260]u8) ?[]const u8 {
        if (self.max == 0) return null;
        var ln: usize = 0;
        for (0..self.max) |si| {
            if (!self.valid[si]) return null;
            ln = appendLfnSlot(out, ln, self.slots[si]);
        }
        return if (ln > 0) out[0..ln] else null;
    }
};

fn appendLfnSlot(out: *[260]u8, start: usize, slot: [13]u8) usize {
    var ln = start;
    for (slot) |ch| {
        if (ch == 0) break;
        if (ln < out.len) {
            out[ln] = ch;
            ln += 1;
        }
    }
    return ln;
}

pub fn scanDir(
    store: SectorStore,
    bpb: Fat32Bpb,
    dir_clus: u32,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), DirEntryView) anyerror!bool,
) anyerror!void {
    var lfn: LfnAccum = .{};
    var cur_opt: ?u32 = dir_clus;
    var guard: usize = 0;
    while (cur_opt) |clus| : (guard += 1) {
        if (guard >= 4096) break;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        if (!try scanClusterSectors(store, bpb.spc, base_lba, &lfn, ctx, visit)) return;
        cur_opt = bpb.nextClusterStore(store, clus);
    }
}

fn scanClusterSectors(
    store: SectorStore,
    spc: u32,
    base_lba: u32,
    lfn: *LfnAccum,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), DirEntryView) anyerror!bool,
) anyerror!bool {
    for (0..spc) |s| {
        var blk: sd_image.Block = undefined;
        const lba = base_lba + @as(u32, @intCast(s));
        if (!store.readBlock(lba, &blk)) return false;
        if (!try scanDirBlock(&blk, lba, lfn, ctx, visit)) return false;
    }
    return true;
}

fn scanDirBlock(
    blk: *const sd_image.Block,
    lba: u32,
    lfn: *LfnAccum,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), DirEntryView) anyerror!bool,
) anyerror!bool {
    var off: usize = 0;
    while (off + 32 <= 512) : (off += 32) {
        const e = blk[off .. off + 32];
        if (e[0] == 0x00) return false;
        if (e[0] == 0xE5 or (e[11] != 0x0F and (e[11] & 0x08) != 0)) {
            lfn.reset();
            continue;
        }
        if (e[11] == 0x0F) {
            lfn.feed(e);
            continue;
        }
        var lfn_buf: [260]u8 = undefined;
        var short_buf: [13]u8 = undefined;
        const name = lfn.assemble(&lfn_buf) orelse decodeShortName(e[0..11], &short_buf);
        lfn.reset();
        const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
        const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
        const keep = try visit(ctx, .{
            .short_lba = lba,
            .short_off = off,
            .first_cluster = (hi << 16) | lo,
            .file_size = std.mem.readInt(u32, e[28..32], .little),
            .is_dir = (e[11] & 0x10) != 0,
            .raw_short = e[0..11].*,
            .name = name,
        });
        if (!keep) return false;
    }
    return true;
}

pub fn findDirMatch(
    store: SectorStore,
    bpb: Fat32Bpb,
    dir_clus: u32,
    target_name: ?[]const u8,
    target_short: ?*const [11]u8,
) !?FoundDirEntry {
    const Ctx = struct { name: ?[]const u8, short: ?*const [11]u8, found: ?FoundDirEntry = null };
    var ctx: Ctx = .{ .name = target_name, .short = target_short };
    try scanDir(store, bpb, dir_clus, &ctx, struct {
        fn visit(c: *Ctx, v: DirEntryView) !bool {
            const matched = if (c.name) |n|
                std.ascii.eqlIgnoreCase(v.name, n)
            else
                std.mem.eql(u8, &v.raw_short, c.short.?);
            if (!matched) return true;
            c.found = .{
                .short_lba = v.short_lba,
                .short_off = v.short_off,
                .first_cluster = v.first_cluster,
                .is_dir = v.is_dir,
            };
            return false;
        }
    }.visit);
    return ctx.found;
}

const SlotPos = struct { lba: u32, off: usize };

pub fn insertDirEntry(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    dir_clus: u32,
    name: []const u8,
    attr: u8,
    first_cluster: u32,
    size: u32,
) !void {
    const tail_idx = try pickShortTail(store, bpb, dir_clus, name);
    var entries: [21]sd_dirent.Entry = undefined;
    const count = sd_dirent.put(&entries, name, tail_idx, attr, first_cluster, size) catch return error.InvalidSdPath;
    var run: [21]SlotPos = undefined;
    var run_len: usize = 0;
    const last_clus = try findFreeSlotsInChain(store, bpb, fat, dir_clus, count, &run, &run_len);
    if (run_len == count) return writeDirSlots(store, run[0..count], entries[0..count]);
    try extendDirForSlots(store, bpb, fat, last_clus, count, &run, &run_len);
    return writeDirSlots(store, run[0..count], entries[0..count]);
}

fn pickShortTail(store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, name: []const u8) !u32 {
    const need_slots = sd_dirent.slots(name) catch return error.InvalidSdPath;
    if (need_slots == 0 or need_slots > 21) return error.InvalidSdPath;
    if (sd_dirent.isShort(name)) return 1;
    var tail_idx: u32 = 1;
    while (tail_idx <= sd_dirent.max_tail) : (tail_idx += 1) {
        const cand = sd_dirent.shortName(name, tail_idx);
        if (try findDirMatch(store, bpb, dir_clus, null, &cand) == null) return tail_idx;
    }
    return error.NoSpaceLeft;
}

fn findFreeSlotsInChain(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    dir_clus: u32,
    need: usize,
    run: *[21]SlotPos,
    run_len: *usize,
) !u32 {
    var cur_opt: ?u32 = dir_clus;
    var last_clus: u32 = dir_clus;
    var guard: usize = 0;
    while (cur_opt) |clus| : (guard += 1) {
        if (guard >= 4096) return error.NoSpaceLeft;
        last_clus = clus;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        if (try scanFreeSlotsInCluster(store, bpb.spc, base_lba, need, run, run_len)) return last_clus;
        const next_c = try fat.readEntry(clus);
        cur_opt = if (next_c >= 2 and next_c < 0x0FFF_FFF8) next_c else null;
    }
    return last_clus;
}

fn scanFreeSlotsInCluster(
    store: SectorStore,
    spc: u32,
    base_lba: u32,
    need: usize,
    run: *[21]SlotPos,
    run_len: *usize,
) !bool {
    for (0..spc) |s| {
        var blk: sd_image.Block = undefined;
        const lba = base_lba + @as(u32, @intCast(s));
        if (!store.readBlock(lba, &blk)) return error.SdIoError;
        var off: usize = 0;
        while (off + 32 <= 512) : (off += 32) {
            if (blk[off] != 0x00 and blk[off] != 0xE5) {
                run_len.* = 0;
                continue;
            }
            run[run_len.*] = .{ .lba = lba, .off = off };
            run_len.* += 1;
            if (run_len.* == need) return true;
        }
    }
    return false;
}

fn extendDirForSlots(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    last_clus: u32,
    need: usize,
    run: *[21]SlotPos,
    run_len: *usize,
) !void {
    const new_clus = try fat.allocCluster();
    const new_base = bpb.clusterLba(new_clus) orelse return error.InvalidFat32Image;
    const z: sd_image.Block = @splat(0);
    for (0..bpb.spc) |s| {
        if (!store.writeBlock(new_base + @as(u32, @intCast(s)), &z)) return error.SdIoError;
    }
    try fat.writeEntry(last_clus, new_clus);
    try fat.flush();
    for (0..bpb.spc) |s| {
        var off: usize = 0;
        while (off + 32 <= 512 and run_len.* < need) : (off += 32) {
            run[run_len.*] = .{ .lba = new_base + @as(u32, @intCast(s)), .off = off };
            run_len.* += 1;
        }
        if (run_len.* == need) return;
    }
    return error.NoSpaceLeft;
}

fn writeDirSlots(store: SectorStore, positions: []const SlotPos, entries: []const sd_dirent.Entry) !void {
    var i: usize = 0;
    while (i < entries.len) {
        const lba = positions[i].lba;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(lba, &blk)) return error.SdIoError;
        while (i < entries.len and positions[i].lba == lba) : (i += 1) {
            @memcpy(blk[positions[i].off..][0..32], &entries[i]);
        }
        if (!store.writeBlock(lba, &blk)) return error.SdIoError;
    }
}

pub fn ensureDirCluster(
    store: SectorStore,
    bpb: Fat32Bpb,
    fat: *FatCache,
    parent_clus: u32,
    seg: []const u8,
) !u32 {
    if (try findDirMatch(store, bpb, parent_clus, seg, null)) |found| {
        if (!found.is_dir or found.first_cluster < 2) return error.InvalidSdPath;
        return found.first_cluster;
    }
    const new_clus = try fat.allocCluster();
    const new_lba = bpb.clusterLba(new_clus) orelse return error.InvalidFat32Image;
    var blk: sd_image.Block = @splat(0);
    for (1..bpb.spc) |s| {
        if (!store.writeBlock(new_lba + @as(u32, @intCast(s)), &blk)) return error.SdIoError;
    }
    const dot = sd_dirent.short(".          ".*, sd_dirent.attr.directory, new_clus, 0);
    const parent_ref = if (parent_clus == bpb.root_clus) 0 else parent_clus;
    const dotdot = sd_dirent.short("..         ".*, sd_dirent.attr.directory, parent_ref, 0);
    @memcpy(blk[0..32], &dot);
    @memcpy(blk[32..64], &dotdot);
    if (!store.writeBlock(new_lba, &blk)) return error.SdIoError;
    try insertDirEntry(store, bpb, fat, parent_clus, seg, sd_dirent.attr.directory, new_clus, 0);
    return new_clus;
}

pub fn decodeShortName(raw: *const [11]u8, out: *[13]u8) []const u8 {
    const base = std.mem.trimEnd(u8, raw[0..8], " ");
    const ext = std.mem.trimEnd(u8, raw[8..11], " ");
    @memcpy(out[0..base.len], base);
    if (ext.len == 0) return out[0..base.len];
    out[base.len] = '.';
    @memcpy(out[base.len + 1 ..][0..ext.len], ext);
    return out[0 .. base.len + 1 + ext.len];
}

pub fn walkFat32Dir(
    allocator: std.mem.Allocator,
    store: SectorStore,
    bpb: Fat32Bpb,
    dir_clus: u32,
    prefix: []const u8,
    depth: usize,
    list_out: *std.ArrayList(SdListItem),
) anyerror!void {
    if (depth > 8) return;
    const Ctx = struct {
        a: std.mem.Allocator,
        st: SectorStore,
        b: Fat32Bpb,
        p: []const u8,
        d: usize,
        out: *std.ArrayList(SdListItem),
    };
    var ctx: Ctx = .{ .a = allocator, .st = store, .b = bpb, .p = prefix, .d = depth, .out = list_out };
    try scanDir(store, bpb, dir_clus, &ctx, struct {
        fn visit(c: *Ctx, v: DirEntryView) !bool {
            if (std.mem.eql(u8, v.name, ".") or std.mem.eql(u8, v.name, "..") or v.name.len == 0) return true;
            const full = if (c.p.len == 0)
                try c.a.dupe(u8, v.name)
            else
                try std.fmt.allocPrint(c.a, "{s}/{s}", .{ c.p, v.name });
            defer c.a.free(full);
            if (c.out.items.len < 2048) {
                const dup = try c.a.dupe(u8, full);
                errdefer c.a.free(dup);
                try c.out.append(c.a, .{
                    .path = dup,
                    .size = if (v.is_dir) 0 else v.file_size,
                    .is_dir = v.is_dir,
                });
            }
            if (v.is_dir and v.first_cluster >= 2) {
                try walkFat32Dir(c.a, c.st, c.b, v.first_cluster, full, c.d + 1, c.out);
            }
            return true;
        }
    }.visit);
}

test "decodeShortName strips padding and omits empty extension" {
    var buf: [13]u8 = undefined;
    try std.testing.expectEqualStrings("README.TXT", decodeShortName("README  TXT", &buf));
    try std.testing.expectEqualStrings("BOOKS", decodeShortName("BOOKS      ", &buf));
}
