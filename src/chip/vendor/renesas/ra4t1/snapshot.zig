//! Snapshot serialization for RA4T1 on-chip peripherals.
const std = @import("std");

const chip_root = @import("../../../root.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const ra4t1 = @import("ra4t1.zig");

pub const Error = file.Error || fields.Error || error{Missing};

const guard_wiring = .{"protection"};
const sci_wiring = .{ "tx_sink", "irq_sink" };

pub fn save(board: anytype, writer: anytype) !void {
    if (board.desc().memory.resolvedPeripherals() != .ra4t1) return;
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, &board.ra4t1);
    try file.writeSectionHeader(writer, .ra4t1, counter.fullCount());
    try body(writer, &board.ra4t1);
}

fn body(writer: anytype, state: *const ra4t1.State) !void {
    try fields.write(writer, state.sysc);
    try fields.writeExcept(writer, state.fcache, guard_wiring);
    try fields.writeExcept(writer, state.pscu, guard_wiring);
    try fields.write(writer, state.mstp);
    try fields.writeExcept(writer, state.port, guard_wiring);
    try fields.writeExcept(writer, state.sci, sci_wiring);
    try fields.write(writer, state.icu);
    try fields.write(writer, state.timers);
    try fields.write(writer, state.flash_ctrl);
}

pub fn load(board: anytype, bytes: []const u8) Error!void {
    if (board.desc().memory.resolvedPeripherals() != .ra4t1) return;
    const section = try file.Reader.find(bytes, .ra4t1) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copy = board.ra4t1;
    try fields.readOver(&cursor, &copy.sysc, .{});
    try fields.readOver(&cursor, &copy.fcache, guard_wiring);
    try fields.readOver(&cursor, &copy.pscu, guard_wiring);
    try fields.readOver(&cursor, &copy.mstp, .{});
    try fields.readOver(&cursor, &copy.port, guard_wiring);
    try fields.readOver(&cursor, &copy.sci, sci_wiring);
    try fields.readOver(&cursor, &copy.icu, .{});
    try fields.readOver(&cursor, &copy.timers, .{});
    try fields.readOver(&cursor, &copy.flash_ctrl, .{});
    if (!cursor.done()) return Error.BadValue;
    board.ra4t1 = copy;
}

const TestBoard = struct {
    machine_desc: *const chip_root.core.machine.Machine,
    ra4t1: ra4t1.State = .{},

    pub fn desc(self: *const TestBoard) *const chip_root.core.machine.Machine {
        return self.machine_desc;
    }
};

test "RA4T1 snapshot save and load are no-ops for non-RA4T1 machines" {
    const catalog = chip_root.core.machine.catalog;
    var board: TestBoard = .{ .machine_desc = &catalog.ra8d2 };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try save(&board, &out.writer);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try load(&board, &.{});
}

test "RA4T1 snapshot round-trips peripheral state while preserving live wiring" {
    const alloc = std.testing.allocator;
    const catalog = chip_root.core.machine.catalog;

    var src: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    src.ra4t1.bindSelf();
    src.ra4t1.bindIrq();
    src.ra4t1.sysc.write(ra4t1.sysc.win_base + ra4t1.sysc.ofs.prcr, 2, 0xA51F);
    src.ra4t1.sysc.write(ra4t1.sysc.win_base + ra4t1.sysc.ofs.sckdivcr, 4, 0x0100_0203);
    src.ra4t1.sysc.bad_keys = 7;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try file.writeHeader(&out.writer);
    try save(&src, &out.writer);

    var dst: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    dst.ra4t1.bindSelf();
    dst.ra4t1.bindIrq();
    const expected_prot = dst.ra4t1.pscu.protection;
    const expected_irq = dst.ra4t1.sci.irq_sink;

    try load(&dst, out.written());
    try std.testing.expectEqual(@as(u32, 0x0100_0203), dst.ra4t1.sysc.sckdivcr);
    try std.testing.expectEqual(@as(u32, 7), dst.ra4t1.sysc.bad_keys);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.pscu.protection);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.fcache.protection);
    try std.testing.expectEqual(expected_prot, dst.ra4t1.port.protection);
    try std.testing.expectEqual(expected_irq, dst.ra4t1.sci.irq_sink);
}

test "RA4T1 snapshot load rejects missing, truncated, or trailing-byte sections atomically" {
    const alloc = std.testing.allocator;
    const catalog = chip_root.core.machine.catalog;

    var src: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    src.ra4t1.sysc.bad_keys = 42;
    var empty_snap: std.Io.Writer.Allocating = .init(alloc);
    defer empty_snap.deinit();
    try file.writeHeader(&empty_snap.writer);

    var dst: TestBoard = .{ .machine_desc = &catalog.ra4t1 };
    dst.ra4t1.sysc.bad_keys = 9;
    try std.testing.expectError(Error.Missing, load(&dst, empty_snap.written()));
    try std.testing.expectEqual(@as(u32, 9), dst.ra4t1.sysc.bad_keys);

    // Build a section with one trailing byte in the payload -> Error.BadValue without mutation.
    var raw_body: std.Io.Writer.Allocating = .init(alloc);
    defer raw_body.deinit();
    try body(&raw_body.writer, &src.ra4t1);
    const payload = raw_body.written();

    var bad_trail: std.Io.Writer.Allocating = .init(alloc);
    defer bad_trail.deinit();
    try file.writeHeader(&bad_trail.writer);
    try file.writeSectionHeader(&bad_trail.writer, .ra4t1, payload.len + 1);
    try bad_trail.writer.writeAll(payload);
    try bad_trail.writer.writeByte(0xEE);
    try std.testing.expectError(Error.BadValue, load(&dst, bad_trail.written()));
    try std.testing.expectEqual(@as(u32, 9), dst.ra4t1.sysc.bad_keys);

    // Truncated payload is rejected without mutating dst.
    var bad_trunc: std.Io.Writer.Allocating = .init(alloc);
    defer bad_trunc.deinit();
    try file.writeHeader(&bad_trunc.writer);
    try file.writeSectionHeader(&bad_trunc.writer, .ra4t1, payload.len - 1);
    try bad_trunc.writer.writeAll(payload[0 .. payload.len - 1]);
    try std.testing.expect(std.meta.isError(load(&dst, bad_trunc.written())));
    try std.testing.expectEqual(@as(u32, 9), dst.ra4t1.sysc.bad_keys);
}
