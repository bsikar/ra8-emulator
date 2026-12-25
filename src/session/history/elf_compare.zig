//! Two builds of one program, side by side: the header, the entry point,
//! the load segments and the symbol table. A regression replay reports this
//! before it runs anything, so a divergence can be read against what the
//! rebuild actually changed.
const history = @import("root.zig");

const std = @import("std");

const elf = @import("ra8_board").image.elf;
const symbols = @import("../symbols.zig");

pub const Error = elf.Error || error{OutOfMemory};

/// What one image says about itself.
pub const Side = struct {
    identity: [16]u8,
    entry: u32,
    flags: u32,
    segments: u16,
    symbols: usize,
};

pub const Report = struct {
    original: Side,
    rebuilt: Side,
    /// Load segments, matched by index, whose address, size or flags differ.
    segments_moved: u32 = 0,
    /// Load segments with the same layout whose bytes differ.
    segments_changed: u32 = 0,
    /// The lowest address at which a same-layout segment's bytes differ.
    first_changed_address: ?u32 = null,
    symbols_added: u32 = 0,
    symbols_removed: u32 = 0,
    symbols_moved: u32 = 0,
    symbols_resized: u32 = 0,
    /// The first symbol, in the rebuilt table's order, that was added, moved
    /// or resized; borrowed from the rebuilt image's bytes.
    first_changed_symbol: ?[]const u8 = null,

    pub fn identical(self: Report) bool {
        return std.mem.eql(u8, &self.original.identity, &self.rebuilt.identity);
    }

    /// Whether the two images agree on everything but their bytes' content:
    /// header, entry, layout and symbols.
    pub fn sameShape(self: Report) bool {
        return self.original.entry == self.rebuilt.entry and self.original.flags == self.rebuilt.flags and
            self.original.segments == self.rebuilt.segments and self.segments_moved == 0 and
            self.symbols_added == 0 and
            self.symbols_removed == 0 and
            self.symbols_moved == 0 and
            self.symbols_resized == 0;
    }
};

fn sideOf(bytes: []const u8, image: elf.Image) Side {
    const head = image.header();
    return .{
        .identity = history.identity(bytes),
        .entry = head.e_entry,
        .flags = head.e_flags,
        .segments = head.e_phnum,
        .symbols = symbols.count(image),
    };
}

pub fn compare(allocator: std.mem.Allocator, original_bytes: []const u8, rebuilt_bytes: []const u8) Error!Report {
    const original = try elf.Image.init(original_bytes);
    const rebuilt = try elf.Image.init(rebuilt_bytes);
    var report: Report = .{ .original = sideOf(original_bytes, original), .rebuilt = sideOf(rebuilt_bytes, rebuilt) };
    compareSegments(&report, original, rebuilt);
    try compareSymbols(allocator, &report, original, rebuilt);
    return report;
}

fn compareSegments(report: *Report, original: elf.Image, rebuilt: elf.Image) void {
    const count = @max(original.segmentCount(), rebuilt.segmentCount());
    var index: u16 = 0;
    while (index < count) : (index += 1) {
        const a = original.loadSegment(index);
        const b = rebuilt.loadSegment(index);
        if (a == null and b == null) continue;
        if (a == null or b == null) {
            report.segments_moved += 1;
            continue;
        }
        const x = a.?;
        const y = b.?;
        if (x.vaddr != y.vaddr or
            x.paddr != y.paddr or
            x.memsz != y.memsz or
            x.flags != y.flags or
            x.bytes.len != y.bytes.len)
        {
            report.segments_moved += 1;
            continue;
        }
        const at = std.mem.indexOfDiff(u8, x.bytes, y.bytes) orelse continue;
        report.segments_changed += 1;
        const address = x.paddr +% @as(u32, @intCast(at));
        if (report.first_changed_address == null or
            address < report.first_changed_address.?) report.first_changed_address = address;
    }
}

fn table(allocator: std.mem.Allocator, image: elf.Image) Error!std.StringHashMap(symbols.Named) {
    var map = std.StringHashMap(symbols.Named).init(allocator);
    errdefer map.deinit();
    var walk = symbols.Walk.init(image);
    while (walk.next()) |symbol| {
        try map.put(symbol.name, symbol);
    }
    return map;
}

/// Symbols are matched by name, so a name the table repeats counts once.
fn compareSymbols(allocator: std.mem.Allocator, report: *Report, original: elf.Image, rebuilt: elf.Image) Error!void {
    var before = try table(allocator, original);
    defer before.deinit();
    var after = try table(allocator, rebuilt);
    defer after.deinit();
    var kept = after.iterator();
    while (kept.next()) |entry| {
        const old = before.get(entry.key_ptr.*) orelse {
            report.symbols_added += 1;
            continue;
        };
        const moved = old.value != entry.value_ptr.value;
        report.symbols_moved += @intFromBool(moved);
        report.symbols_resized += @intFromBool(!moved and old.size != entry.value_ptr.size);
    }
    var gone = before.keyIterator();
    while (gone.next()) |name| {
        report.symbols_removed += @intFromBool(!after.contains(name.*));
    }
    var walk = symbols.Walk.init(rebuilt);
    while (walk.next()) |symbol| {
        const old = before.get(symbol.name);
        if (old == null or old.?.value != symbol.value or old.?.size != symbol.size) {
            report.first_changed_symbol = symbol.name;
            return;
        }
    }
}

test "elf_compare Report.identical and sameShape detect every layout and symbol delta" {
    const id_a: [16]u8 = @splat(0x11);
    const id_b: [16]u8 = @splat(0x22);
    const base_side: Side = .{ .identity = id_a, .entry = 0x100, .flags = 0, .segments = 1, .symbols = 2 };
    const same: Report = .{ .original = base_side, .rebuilt = base_side };
    try std.testing.expect(same.identical());
    try std.testing.expect(same.sameShape());
    var diff_bytes = same;
    diff_bytes.rebuilt.identity = id_b;
    try std.testing.expect(!diff_bytes.identical());
    try std.testing.expect(diff_bytes.sameShape());
    var moved = diff_bytes;
    moved.segments_moved = 1;
    try std.testing.expect(!moved.sameShape());
    var sym_chg = diff_bytes;
    sym_chg.symbols_resized = 1;
    try std.testing.expect(!sym_chg.sameShape());
}

test "elf_compare compare detects byte diffs and wraps high paddr without u32 overflow" {
    var img_a = buildMinimalElf(0xFFFF_FFFC, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 });
    var img_b = buildMinimalElf(0xFFFF_FFFC, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x99 });
    const rep_same = try compare(std.testing.allocator, &img_a, &img_a);
    try std.testing.expect(rep_same.identical());
    try std.testing.expectEqual(@as(u32, 0), rep_same.segments_changed);
    const rep_diff = try compare(std.testing.allocator, &img_a, &img_b);
    try std.testing.expect(!rep_diff.identical());
    try std.testing.expect(rep_diff.sameShape());
    try std.testing.expectEqual(@as(u32, 1), rep_diff.segments_changed);
    try std.testing.expectEqual(@as(?u32, 0x0000_0001), rep_diff.first_changed_address);
}

fn buildMinimalElf(paddr: u32, payload: []const u8) [52 + 32 + 6]u8 {
    var buf: [52 + 32 + 6]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1; // ELFCLASS32
    buf[5] = 1; // ELFDATA2LSB
    buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, buf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, buf[18..20], 40, .little); // EM_ARM
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 0x101, .little); // e_entry
    std.mem.writeInt(u32, buf[28..32], 52, .little); // e_phoff
    std.mem.writeInt(u16, buf[40..42], 52, .little); // e_ehsize
    std.mem.writeInt(u16, buf[42..44], 32, .little); // e_phentsize
    std.mem.writeInt(u16, buf[44..46], 1, .little); // e_phnum
    std.mem.writeInt(u32, buf[52..56], elf.pt_load, .little);
    std.mem.writeInt(u32, buf[56..60], 84, .little); // p_offset
    std.mem.writeInt(u32, buf[60..64], paddr, .little); // p_vaddr
    std.mem.writeInt(u32, buf[64..68], paddr, .little); // p_paddr
    std.mem.writeInt(u32, buf[68..72], @intCast(payload.len), .little); // p_filesz
    std.mem.writeInt(u32, buf[72..76], @intCast(payload.len), .little); // p_memsz
    std.mem.writeInt(u32, buf[76..80], 5, .little); // PF_R | PF_X
    @memcpy(buf[84..][0..payload.len], payload);
    return buf;
}
