//! The memory map of an image as text (RA8EMU-1093, moved from the
//! `--map` command): one block per linker region (name, range, used/total,
//! percent) with the sections that run there underneath, then the stack
//! reservation, then any section that fits no region. The numbers are
//! region_map.zig's; this file only lays them out.

const elf = @import("ra8_board").image.elf;
const region_map = @import("map.zig");
const sections = @import("../../sections.zig");

/// The map of `image` over `regions`, as text.
pub fn render(writer: anytype, image: elf.Image, regions: []const region_map.Region) !void {
    const map = try region_map.build(image, regions);
    for (regions, 0..) |region, index| {
        try regionLine(writer, region, map.used[index]);
        try sectionsIn(writer, image, regions, index);
    }
    try stackLine(writer, map);
    if (map.outside != 0) {
        try writer.print("outside every region: {d} sections, {d} bytes\n", .{ map.outside, map.outside_bytes });
        try sectionsIn(writer, image, regions, null);
    }
}

fn regionLine(writer: anytype, region: region_map.Region, used: u64) !void {
    const last = if (region.size == 0) @as(u64, region.base) else @as(u64, region.base) + region.size - 1;
    const tenths = if (region.size == 0) 0 else used * 1000 / region.size;
    try writer.print("{s: <8} 0x{x:0>8}-0x{x:0>8}  {d: >8} / {d: >8} bytes  {d}.{d}%\n", .{
        region.name, region.base, last, used, region.size, tenths / 10, tenths % 10,
    });
}

/// The sections placed in region `wanted` (null: in none), each where it
/// runs and, for a stored copy, where it is stored.
fn sectionsIn(writer: anytype, image: elf.Image, regions: []const region_map.Region, wanted: ?usize) !void {
    var index: u16 = 0;
    while (index < image.header().e_shnum) : (index += 1) {
        const found = sections.read(image, index) orelse continue;
        if (found.size == 0) continue;
        if (region_map.regionAt(regions, found.vma, found.size) == wanted) try runLine(writer, found);
        if (!found.stored() or found.lma == found.vma) continue;
        if (region_map.regionAt(regions, found.lma, found.size) == wanted) try storedLine(writer, found);
    }
}

fn runLine(writer: anytype, found: sections.Section) !void {
    if (found.stored() and found.lma != found.vma) {
        try writer.print(
            "  {s: <30} run  0x{x:0>8}  load 0x{x:0>8}  {d: >8}\n",
            .{ found.name, found.vma, found.lma, found.size },
        );
    } else {
        try writer.print(
            "  {s: <30} run  0x{x:0>8}                   {d: >8}\n",
            .{ found.name, found.vma, found.size },
        );
    }
}

fn storedLine(writer: anytype, found: sections.Section) !void {
    try writer.print(
        "  {s: <30} load 0x{x:0>8}  (runs at 0x{x:0>8})  {d: >8}\n",
        .{ found.name, found.lma, found.vma, found.size },
    );
}

fn stackLine(writer: anytype, map: region_map.Map) !void {
    const stack = map.stack orelse return writer.writeAll(
        "stack    not found (no g_ra8_ls_stack_top / g_ra8_ls_stack_size)\n",
    );
    const where = if (stack.region) |index| map.regions[index].name else "no region";
    const last = if (stack.size == 0) stack.base else stack.base +% stack.size -% 1;
    try writer.print("stack    0x{x:0>8}-0x{x:0>8}  {d: >8} bytes in {s}\n", .{
        stack.base, last, stack.size, where,
    });
}

test "region map text regionLine handles zero-size base 0 without underflow and formats percent" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try regionLine(&out.writer, .{ .name = "EMPTY", .base = 0, .size = 0 }, 0);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0x00000000-0x00000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0.0%") != null);
    out.clearRetainingCapacity();
    try regionLine(&out.writer, .{ .name = "SRAM", .base = 0x2200_0000, .size = 1000 }, 255);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0x22000000-0x220003e7") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "25.5%") != null);
}

test "region map text runLine, storedLine, and stackLine format all branches" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const sec: sections.Section = .{
        .name = ".data",
        .vma = 0x2200_0000,
        .lma = 0x0200_1000,
        .size = 64,
        .kind = .initialised,
    };
    try runLine(&out.writer, sec);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "load 0x02001000") != null);
    out.clearRetainingCapacity();
    try storedLine(&out.writer, sec);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "(runs at 0x22000000)") != null);
    out.clearRetainingCapacity();
    const regs = [_]region_map.Region{.{ .name = "SRAM", .base = 0x2200_0000, .size = 0x1000 }};
    try stackLine(&out.writer, .{ .regions = &regs, .stack = null });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "not found") != null);
    out.clearRetainingCapacity();
    try stackLine(&out.writer, .{ .regions = &regs, .stack = .{ .base = 0x2200_0000, .size = 0, .region = 0 } });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "0x22000000-0x22000000") != null);
}

const std = @import("std");
