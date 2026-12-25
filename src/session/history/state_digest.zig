//! The digest and the first difference of save streams taken from two
//! builds of one program.
//!
//! A checkpoint's object is the run's whole save stream, which names the
//! image it ran and holds the image's own bytes in guest memory and OSPI
//! NOR. Two builds that behave alike must still digest alike, so the image
//! section is left out and guest memory and OSPI NOR normalize unmutated
//! read-only and load-copy image bytes while catching post-load guest writes
//! (state_memory.zig, state_storage.zig). Everything else, every core's
//! registers and every board section, is hashed as written.
const chip = @import("ra8_chip");

const std = @import("std");

const fields = @import("ra8_board").snapshot.run.fields;
const file = @import("ra8_board").snapshot.run.file;
const memory = @import("state_memory.zig");
const regs_mod = @import("ra8_chip").core.cpu.regs;
const storage = @import("state_storage.zig");

pub const Digest = [16]u8;
pub const Error = file.Error || fields.Error || memory.Error || storage.Error || error{WriteFailed};

const Units = @import("../board/state.zig").Units;

/// Room for a debug-units section of one or two cores.
const debug_scratch: usize = 1 << 15;

/// The debug-units section with each core's slot clock cleared. That clock
/// counts the slots of the run command in flight, so it follows how the run
/// was chunked into commands and not what the guest did; every other field
/// is the debug unit's own state and stays.
fn withoutRunBookkeeping(payload: []const u8, out: []u8) Error![]const u8 {
    var cursor: fields.Cursor = .{ .bytes = payload };
    var writer: std.Io.Writer = .fixed(out);
    const cores = try fields.read(u8, &cursor);
    try fields.write(&writer, cores);
    for (0..cores) |_| {
        var units = try fields.read(Units, &cursor);
        units.count = .{};
        try fields.write(&writer, units);
    }
    if (!cursor.done()) return Error.BadValue;
    return writer.buffered();
}

fn isMemory(kind: file.Kind) bool {
    return kind == .memory or kind == .second_memory;
}

/// Blake3-128 over the stream's sections but the image's, with memory and
/// OSPI NOR normalized under `mask` (`mask.a` is this stream's image).
pub fn digest(stream: []const u8, mask: memory.Mask) Error!Digest {
    var hasher = std.crypto.hash.Blake3.init(.{});
    var reader = try file.Reader.open(stream);
    while (try reader.next()) |section| {
        if (section.kind == .image) continue;
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, @backingInt(section.kind))));
        if (isMemory(section.kind)) {
            memory.hash(
                &hasher,
                try memory.parse(section.payload),
                mask.forCore(if (section.kind == .second_memory) 1 else 0),
            );
        } else if (section.kind == .storage) {
            storage.hash(&hasher, try storage.parse(section.payload), mask.forCore(0));
        } else if (section.kind == .debug_units) {
            var scratch: [debug_scratch]u8 = undefined;
            hasher.update(try withoutRunBookkeeping(section.payload, &scratch));
        } else {
            hasher.update(section.payload);
        }
    }
    var full: [32]u8 = undefined;
    hasher.final(&full);
    return full[0..16].*;
}

/// Whether `expected` (under `mask`) and `actual` (under `mask.flipped()`)
/// digest alike.
pub fn equal(expected: []const u8, actual: []const u8, mask: memory.Mask) Error!bool {
    return std.mem.eql(u8, &(try digest(expected, mask)), &(try digest(actual, mask.flipped())));
}

/// What first differs: a register, a byte of memory, or a whole section
/// that is not told apart further.
pub const Place = union(enum) {
    register: struct { name: []const u8, expected: u32, actual: u32 },
    memory: memory.Spot,
    section: file.Kind,
};

/// The first difference, with the core it belongs to (the core whose state
/// section differs, else core 0) and both cores' program counters.
const Difference = struct {
    core: u8,
    pc_expected: u32,
    pc_actual: u32,
    place: Place,
};

fn registersOf(section: file.Section) Error!struct { core: u8, regs: regs_mod.Regs } {
    comptime std.debug.assert(std.mem.eql(u8, chip.core.cpu.snapshot.saved[0], "regs"));
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    const core = try fields.read(u8, &cursor);
    return .{ .core = core, .regs = try fields.read(regs_mod.Regs, &cursor) };
}

/// The first register of `b` that is not `a`'s, by name.
fn firstRegister(a: regs_mod.Regs, b: regs_mod.Regs) ?Place {
    inline for (@typeInfo(regs_mod.Regs).@"struct".field_names) |name| {
        if (compareRegisterField(name, @field(a, name), @field(b, name))) |place| return place;
    }
    return null;
}

fn compareRegisterField(comptime name: []const u8, x: anytype, y: @TypeOf(x)) ?Place {
    switch (@typeInfo(@TypeOf(x))) {
        .int => if (x != y) return .{ .register = .{ .name = name, .expected = x, .actual = y } },
        .array => |array| if (array.child == u32) return compareRegArray(name, array.len, x, y),
        else => if (!std.meta.eql(x, y)) return .{ .register = .{ .name = name, .expected = 0, .actual = 0 } },
    }
    return null;
}

fn compareRegArray(comptime name: []const u8, comptime len: usize, x: [len]u32, y: [len]u32) ?Place {
    inline for (0..len) |i| {
        if (x[i] != y[i]) return .{ .register = .{
            .name = if (comptime std.mem.eql(u8, name, "low"))
                std.fmt.comptimePrint("r{d}", .{i})
            else
                std.fmt.comptimePrint("{s}[{d}]", .{ name, i }),
            .expected = x[i],
            .actual = y[i],
        } };
    }
    return null;
}

/// The first place the two streams differ, or null when they digest alike.
/// Sections are compared in stream order: a core's registers before the
/// rest of its state, memory by address.
pub fn first(expected: []const u8, actual: []const u8, mask: memory.Mask) Error!?Difference {
    var a = try file.Reader.open(expected);
    var b = try file.Reader.open(actual);
    var core: u8 = 0;
    while (true) {
        const x = try nextSection(&a);
        const y = try nextSection(&b);
        const one = x orelse {
            const two = y orelse return null;
            return try finish(expected, actual, core, .{ .section = two.kind });
        };
        const two = y orelse return try finish(expected, actual, core, .{ .section = one.kind });
        if (one.kind != two.kind) return try finish(expected, actual, core, .{ .section = one.kind });
        if (try compareSectionPair(expected, actual, one, two, mask, &core)) |diff| return diff;
    }
}

fn compareSectionPair(
    expected: []const u8,
    actual: []const u8,
    one: anytype,
    two: anytype,
    mask: memory.Mask,
    core: *u8,
) Error!?Difference {
    core.* = if (one.kind == .second or one.kind == .second_memory) 1 else 0;
    if (one.kind == .cpu) {
        const ra = try registersOf(one);
        core.* = ra.core;
        if (firstRegister(ra.regs, (try registersOf(two)).regs)) |place| {
            return try finish(expected, actual, core.*, place);
        }
    }
    if (isMemory(one.kind)) return compareMemorySection(expected, actual, one, two, mask, core.*);
    if (one.kind == .storage) return compareStorageSection(expected, actual, one, two, mask);
    if (one.kind == .debug_units) return compareDebugSection(expected, actual, one, two);
    if (!std.mem.eql(u8, one.payload, two.payload)) {
        return try finish(expected, actual, core.*, .{ .section = one.kind });
    }
    return null;
}

fn compareMemorySection(
    expected: []const u8,
    actual: []const u8,
    one: anytype,
    two: anytype,
    mask: memory.Mask,
    core: u8,
) Error!?Difference {
    const pa = try memory.parse(one.payload);
    const pb = try memory.parse(two.payload);
    if (memory.firstDifference(pa, pb, mask.forCore(core))) |spot| {
        return try finish(expected, actual, core, .{ .memory = spot });
    }
    if (!std.mem.eql(u8, pa.tail, pb.tail)) return try finish(expected, actual, core, .{ .section = one.kind });
    return null;
}

fn compareStorageSection(
    expected: []const u8,
    actual: []const u8,
    one: anytype,
    two: anytype,
    mask: memory.Mask,
) Error!?Difference {
    return switch (storage.compare(try storage.parse(one.payload), try storage.parse(two.payload), mask.forCore(0))) {
        .none => null,
        .section => try finish(expected, actual, 0, .{ .section = .storage }),
        .memory => |spot| try finish(expected, actual, 0, .{ .memory = spot }),
    };
}

fn compareDebugSection(
    expected: []const u8,
    actual: []const u8,
    one: anytype,
    two: anytype,
) Error!?Difference {
    var scratch: [2][debug_scratch]u8 = undefined;
    const left = try withoutRunBookkeeping(one.payload, &scratch[0]);
    const right = try withoutRunBookkeeping(two.payload, &scratch[1]);
    if (!std.mem.eql(u8, left, right)) {
        return try finish(expected, actual, try debugCore(left, right), .{ .section = one.kind });
    }
    return null;
}

/// Attribute a normalized debug section to the first differing core.
fn debugCore(left: []const u8, right: []const u8) Error!u8 {
    var a: fields.Cursor = .{ .bytes = left };
    var b: fields.Cursor = .{ .bytes = right };
    const count = try fields.read(u8, &a);
    if (count != try fields.read(u8, &b)) return 0;
    for (0..count) |index| {
        const start_a = a.at;
        const start_b = b.at;
        _ = try fields.read(Units, &a);
        _ = try fields.read(Units, &b);
        if (!std.mem.eql(u8, left[start_a..a.at], right[start_b..b.at])) return @intCast(index);
    }
    return 0;
}

fn nextSection(reader: *file.Reader) Error!?file.Section {
    while (try reader.next()) |section| {
        if (section.kind != .image) return section;
    }
    return null;
}

/// `core`'s program counter in `stream`, zero when it holds none.
pub fn pcOf(stream: []const u8, core: u8) Error!u32 {
    var reader = try file.Reader.open(stream);
    while (try reader.next()) |section| {
        if (section.kind != .cpu) continue;
        const found = try registersOf(section);
        if (found.core == core) return found.regs.pc;
    }
    return 0;
}

fn finish(expected: []const u8, actual: []const u8, core: u8, place: Place) Error!Difference {
    return .{
        .core = core,
        .pc_expected = try pcOf(expected, core),
        .pc_actual = try pcOf(actual, core),
        .place = place,
    };
}

fn testAppendSection(out: *std.Io.Writer.Allocating, kind: file.Kind, payload: []const u8) !void {
    try file.writeSectionHeader(&out.writer, kind, payload.len);
    try out.writer.writeAll(payload);
}

fn testCpuPayload(alloc: std.mem.Allocator, core: u8, r3: u32, pc: u32) ![]u8 {
    var regs: regs_mod.Regs = .{};
    regs.low[3] = r3;
    regs.pc = pc;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try fields.write(&out.writer, core);
    try fields.write(&out.writer, regs);
    return alloc.dupe(u8, out.written());
}

fn testDebugPayload(alloc: std.mem.Allocator, units: []const Units, trailing: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try fields.write(&out.writer, @as(u8, @intCast(units.len)));
    for (units) |u| {
        try fields.write(&out.writer, u);
    }
    try out.writer.writeAll(trailing);
    return alloc.dupe(u8, out.written());
}

test "digest skips image sections, zeroes debug run bookkeeping, and rejects trailing debug bytes" {
    const alloc = std.testing.allocator;
    const mask: memory.Mask = .{ .a = null, .b = null };

    var u_a: Units = .{};
    u_a.count.slots = 10;
    var u_b: Units = .{};
    u_b.count.slots = 999;
    const dbg_a = try testDebugPayload(alloc, &.{u_a}, &.{});
    defer alloc.free(dbg_a);
    const dbg_b = try testDebugPayload(alloc, &.{u_b}, &.{});
    defer alloc.free(dbg_b);
    const dbg_bad = try testDebugPayload(alloc, &.{u_a}, &.{0xFF});
    defer alloc.free(dbg_bad);

    var s_a: std.Io.Writer.Allocating = .init(alloc);
    defer s_a.deinit();
    try file.writeHeader(&s_a.writer);
    try testAppendSection(&s_a, .image, "build-one.elf");
    try testAppendSection(&s_a, .debug_units, dbg_a);

    var s_b: std.Io.Writer.Allocating = .init(alloc);
    defer s_b.deinit();
    try file.writeHeader(&s_b.writer);
    try testAppendSection(&s_b, .image, "build-two-different-len.elf");
    try testAppendSection(&s_b, .debug_units, dbg_b);

    try std.testing.expect(try equal(s_a.written(), s_b.written(), mask));
    try std.testing.expectEqual(@as(?Difference, null), try first(s_a.written(), s_b.written(), mask));

    var s_bad: std.Io.Writer.Allocating = .init(alloc);
    defer s_bad.deinit();
    try file.writeHeader(&s_bad.writer);
    try testAppendSection(&s_bad, .debug_units, dbg_bad);
    try std.testing.expectError(Error.BadValue, digest(s_bad.written(), mask));
}

test "pcOf extracts core PCs and first reports exact register, section, and extra-section diffs" {
    const alloc = std.testing.allocator;
    const mask: memory.Mask = .{ .a = null, .b = null };

    const cpu0_a = try testCpuPayload(alloc, 0, 0x1111, 0x0200_1000);
    defer alloc.free(cpu0_a);
    const cpu0_b = try testCpuPayload(alloc, 0, 0x2222, 0x0200_2000);
    defer alloc.free(cpu0_b);
    const cpu1 = try testCpuPayload(alloc, 1, 0x3333, 0x0200_3000);
    defer alloc.free(cpu1);

    var s_a: std.Io.Writer.Allocating = .init(alloc);
    defer s_a.deinit();
    try file.writeHeader(&s_a.writer);
    try testAppendSection(&s_a, .cpu, cpu0_a);
    try testAppendSection(&s_a, .cpu, cpu1);

    var s_b: std.Io.Writer.Allocating = .init(alloc);
    defer s_b.deinit();
    try file.writeHeader(&s_b.writer);
    try testAppendSection(&s_b, .cpu, cpu0_b);
    try testAppendSection(&s_b, .cpu, cpu1);

    try std.testing.expectEqual(@as(u32, 0x0200_1000), try pcOf(s_a.written(), 0));
    try std.testing.expectEqual(@as(u32, 0x0200_3000), try pcOf(s_a.written(), 1));
    try std.testing.expectEqual(@as(u32, 0), try pcOf(s_a.written(), 2));

    const diff = (try first(s_a.written(), s_b.written(), mask)).?;
    try std.testing.expectEqual(@as(u8, 0), diff.core);
    try std.testing.expectEqual(@as(u32, 0x0200_1000), diff.pc_expected);
    try std.testing.expectEqual(@as(u32, 0x0200_2000), diff.pc_actual);
    try std.testing.expectEqualStrings("r3", diff.place.register.name);
    try std.testing.expectEqual(@as(u32, 0x1111), diff.place.register.expected);
    try std.testing.expectEqual(@as(u32, 0x2222), diff.place.register.actual);

    // Extra trailing section in actual is reported cleanly without unwrap traps.
    var s_extra: std.Io.Writer.Allocating = .init(alloc);
    defer s_extra.deinit();
    try s_extra.writer.writeAll(s_a.written());
    try testAppendSection(&s_extra, .timers, "t1");
    const extra_diff = (try first(s_a.written(), s_extra.written(), mask)).?;
    try std.testing.expectEqual(Place{ .section = .timers }, extra_diff.place);
}

test "first attributes debug_units differences to the differing core" {
    const alloc = std.testing.allocator;
    const mask: memory.Mask = .{ .a = null, .b = null };

    const core0: Units = .{};
    var u1_a: Units = .{};
    var u1_b: Units = .{};
    u1_a.started = false;
    u1_b.started = true;

    const dbg_a = try testDebugPayload(alloc, &.{ core0, u1_a }, &.{});
    defer alloc.free(dbg_a);
    const dbg_b = try testDebugPayload(alloc, &.{ core0, u1_b }, &.{});
    defer alloc.free(dbg_b);

    var s_a: std.Io.Writer.Allocating = .init(alloc);
    defer s_a.deinit();
    try file.writeHeader(&s_a.writer);
    try testAppendSection(&s_a, .debug_units, dbg_a);

    var s_b: std.Io.Writer.Allocating = .init(alloc);
    defer s_b.deinit();
    try file.writeHeader(&s_b.writer);
    try testAppendSection(&s_b, .debug_units, dbg_b);

    const diff = (try first(s_a.written(), s_b.written(), mask)).?;
    try std.testing.expectEqual(@as(u8, 1), diff.core);
    try std.testing.expectEqual(Place{ .section = .debug_units }, diff.place);
}
