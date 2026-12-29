//! A whole board in a snapshot (RA8EMU-688): a `part` section naming the
//! part, then every board-owned section in kind order.
//!
//! Guest memory and the cores are not board fields, so the run that owns
//! them saves them beside this (RA8EMU-660). Preparation decodes every
//! section into detached guest resources while retaining the target's wiring.
//! Only a successful preparation can commit those resources to the live board.
const board_root = @import("../root.zig");
const builtin = @import("builtin");
const chip = @import("ra8_chip");
const components = @import("ra8_components");
const custom_part_snap = @import("custom_part.zig");
const periph_ext = @import("periph_ext.zig");
const rsip_snap = @import("rsip.zig");
const rswitch = @import("rswitch.zig");
const sd = @import("sd.zig");
const storage = @import("storage.zig");
const usb = @import("usb.zig");
const wire = @import("wire.zig");
const wired = @import("wired.zig");

const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const fpb_ra4t1 = board_root.vendor.renesas.fpb_ra4t1;
pub const inputs = @import("inputs.zig");
pub const inventory = @import("inventory.zig");
const Part = @import("ra8_chip").core.part.Part;
const time = @import("ra8_chip").snapshot.time;

const catalog = chip.core.machine.catalog;
const Machine = chip.core.machine.Machine;
pub const Error = file.Error || fields.Error || error{ Missing, WrongPart, UnsupportedAttachments };
pub const named_part_tag: u8 = 0xFF;

/// The board-shaped sections after time, in kind order. Appending is a
/// format change.
const sections = .{
    chip.snapshot.timers,
    chip.periph.sci.snapshot,
    sd,
    wire,
    chip.periph.drw.snapshot,
    chip.periph.glcdc.snapshot,
    components.eink.snapshot,
    chip.snapshot.clocks,
    chip.snapshot.security,
    chip.snapshot.controllers,
    storage,
    chip.snapshot.signals,
    chip.snapshot.datapath,
    chip.snapshot.media,
    wired,
    chip.snapshot.channels,
    usb,
    rswitch,
    chip.periph.npu.snapshot,
    components.esp_hosted.snapshot,
    chip.vendor.renesas.ra4t1.snapshot,
    chip.vendor.himax.hx6538.snapshot,
    rsip_snap,
    periph_ext,
};

pub fn save(board: anytype, writer: anytype) !void {
    return saveMode(board, writer, false);
}

/// The outer owner has validated and will serialize its typed attachment graph.
pub fn saveAttached(board: anytype, writer: anytype) !void {
    return saveMode(board, writer, true);
}

fn saveMode(board: anytype, writer: anytype, owned: bool) !void {
    if (!owned and board.asks.needsOwner()) return error.UnsupportedAttachments;
    comptime if (!inventory.complete(@TypeOf(board.*))) @compileError("unclassified Board snapshot field");
    try writePart(boardDesc(board), writer);
    try time.save(&board.time, writer);
    inline for (sections) |section| {
        try section.save(board, writer);
    }
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try board.bus.saveSnapshot(&counter.writer);
    try file.writeSectionHeader(writer, .registry, counter.fullCount());
    try board.bus.saveSnapshot(writer);
    try inputs.save(board, writer);
    try custom_part_snap.save(board, writer);
}

/// Restores every board section, leaving the live board unchanged on error.
pub fn load(board: anytype, bytes: []const u8) !void {
    var staged = try prepare(board, bytes);
    defer staged.deinit();
    staged.commit(board);
}

fn decode(board: anytype, bytes: []const u8) LoadError()!void {
    try machineOf(boardDesc(board), bytes);
    try time.load(&board.time, bytes);
    inline for (sections) |section| {
        try section.load(board, bytes);
    }
    const registry = try file.Reader.find(bytes, .registry) orelse return Error.Missing;
    try board.bus.loadSnapshot(registry.payload);
}

/// Every error a load can end in: this file's and each section's.
fn LoadError() type {
    comptime var all = Error || time.Error || error{OutOfMemory};
    inline for (sections) |section| {
        all = all || section.Error;
    }
    return all;
}

/// A shallow copy keeps all wiring aimed at the stable live addresses. Only
/// owned variable-size guest resources are detached and rebuilt in the copy.
pub fn Prepared(comptime B: type) type {
    return struct {
        next: *B,
        reboot: ?chip.core.reboot.Reboot = null,
        disk: []const u8 = &.{},
        custom_part_rollback: ?[]u8 = null,

        pub fn deinit(self: *@This()) void {
            if (self.custom_part_rollback) |rollback| {
                if (self.next.custom_part) |*cp| cp.loadSnapshot(rollback) catch |err| {
                    std.log.warn("custom_part rollback failed: {s}", .{@errorName(err)});
                };
                self.next.custom_part.?.allocator.free(rollback);
                self.custom_part_rollback = null;
            }
            resourcesFree(self.next);
            heap.destroy(self.next);
        }

        pub fn commit(self: *@This(), live: *B) void {
            if (self.custom_part_rollback) |rollback| {
                if (live.custom_part) |cp| cp.allocator.free(rollback);
                self.custom_part_rollback = null;
            }
            live.c6.wire.bridge.closeFlows();
            self.next.c6.wire.bridge = live.c6.wire.bridge;
            rebaseUsb(self.next, live);
            @memcpy(live.usb.stick.disk, self.disk);
            if (self.next.nor.inverted.len == 0 and live.nor.inverted.len == self.next.nor.capacity) {
                live.nor.clearDirtySectors();
                self.next.nor.inverted = live.nor.inverted;
                live.nor.inverted = &.{};
            }
            resourcesFree(live);
            live.* = self.next.*;
            if (live.desc().memory.resolvedPeripherals() == .ra4t1) {
                fpb_ra4t1.bind(live);
            }
            if (self.reboot) |saved| live.reboot.?.* = saved;
            // Ownership was transferred; deinit only releases empty resources.
            resourcesDetach(self.next);
        }
    };
}

pub fn prepare(board: anytype, bytes: []const u8) !Prepared(@TypeOf(board.*)) {
    return prepareMode(board, bytes, false);
}

/// Only the outer typed attachment owner may commit this preparation.
pub fn prepareAttached(board: anytype, bytes: []const u8) !Prepared(@TypeOf(board.*)) {
    return prepareMode(board, bytes, true);
}

fn prepareMode(board: anytype, bytes: []const u8, owned: bool) !Prepared(@TypeOf(board.*)) {
    if (!owned and board.asks.needsOwner()) return error.UnsupportedAttachments;
    try machineOf(boardDesc(board), bytes);
    const B = @TypeOf(board.*);
    const next = try heap.create(B);
    next.* = board.*;
    resourcesDetach(next);
    var staged: Prepared(B) = .{ .next = next };
    errdefer staged.deinit();
    try decode(next, bytes);
    const loaded = try inputs.load(next, bytes);
    const cp_decoded = try custom_part_snap.prepare(next, bytes);
    if (cp_decoded.payload) |payload| {
        staged.custom_part_rollback = try custom_part_snap.captureRollback(next);
        try custom_part_snap.applyPayload(next, payload);
    }
    staged.reboot = loaded.reboot;
    staged.disk = loaded.disk;
    return staged;
}

fn resourcesDetach(board: anytype) void {
    board.sd.img.blocks = .init(board.sd.img.allocator);
    board.host_card.img.blocks = .init(board.host_card.img.allocator);
    board.options.otp.written = .init(board.options.otp.written.allocator);
    board.nor.inverted = &.{};
    board.nor.dirty = &.{};
    board.panel.planes.image = .{};
    board.panel.planes.glass = .{};
    board.bus.cells = .init(board.bus.cells.allocator);
    board.c6.wire.bridge = .{};
}

fn resourcesFree(board: anytype) void {
    board.sd.deinit();
    board.host_card.deinit();
    board.options.deinit();
    board.nor.deinit();
    board.panel.planes.deinit();
    board.bus.cells.deinit();
}

fn rebaseUsb(next: anytype, live: anytype) void {
    const data = next.usb.stick.data;
    if (data.len == 0) return;
    const at = @intFromPtr(data.ptr);
    const lo = @intFromPtr(&next.usb.stick.scratch);
    if (at >= lo and at - lo < next.usb.stick.scratch.len) {
        next.usb.stick.data = live.usb.stick.scratch[at - lo ..][0..data.len];
    }
}

pub fn boardDesc(board: anytype) *const Machine {
    const B = @TypeOf(board.*);
    if (@hasDecl(B, "desc")) return board.desc();
    return catalog.ofPart(board.part);
}

fn writePart(desc: *const Machine, writer: anytype) !void {
    if (desc.name.len == 0) return error.BadValue;
    try file.writeSectionHeader(writer, .part, 1 + desc.name.len);
    try writer.writeByte(named_part_tag);
    try writer.writeAll(desc.name);
}

/// Returns the machine name encoded in `bytes`'s `.part` section.
pub fn machineNameOf(bytes: []const u8) Error![]const u8 {
    const section = try file.Reader.find(bytes, .part) orelse return Error.Missing;
    if (section.payload.len == 0) return Error.Truncated;
    if (section.payload[0] != named_part_tag) return Error.BadValue;
    const name = section.payload[1..];
    if (name.len == 0) return Error.BadValue;
    return name;
}

/// Refuses a file without a part section or from a different machine.
pub fn machineOf(expected: *const Machine, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .part) orelse return Error.Missing;
    if (section.payload.len == 0) return Error.Truncated;
    if (section.payload[0] != named_part_tag) return Error.WrongPart;
    const name = section.payload[1..];
    if (name.len == 0) return Error.BadValue;
    if (!std.mem.eql(u8, name, expected.name)) return Error.WrongPart;
}

/// Refuses a file without a part section or from a different shipped part.
pub fn partOf(expected: Part, bytes: []const u8) Error!void {
    return machineOf(catalog.ofPart(expected), bytes);
}

test {
    std.testing.refAllDecls(@This());
    _ = custom_part_snap;
    _ = rsip_snap;
}

const TestBoard = board_root.board.Board;
const TestStore = chip.core.cpu.memory.store.Store;
const TestGuest = chip.core.cpu.memory.guest.Guest;

fn testAttachBoard(board: *TestBoard, core: TestGuest) !void {
    try board_root.wiring.attachBlocks(board, core);
    try board_root.wiring.primeWindows(board, core, board_root.wiring.cpu0Windows(board));
}

/// A store and the board attached to it, built in place so the board's
/// wiring points at this rig and not at a copy.
const TestRig = struct {
    store: TestStore,
    board: TestBoard,

    fn build(rig: *TestRig) !void {
        rig.store = try TestStore.init(null);
        errdefer rig.store.deinit();
        rig.board = TestBoard.init(std.testing.allocator);
        errdefer rig.board.deinit();
        try testAttachBoard(&rig.board, .{ .store = &rig.store });
    }

    fn deinit(rig: *TestRig) void {
        rig.board.deinit();
        rig.store.deinit();
    }
};

fn testSaved(board: *const TestBoard, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "a whole board loaded into a fresh one saves the same bytes" {
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    rig.board.c6.reply = .{0x5A};
    rig.board.c6.wire.replies_sent = 6;
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try testSaved(&rig.board, &first);

    var fresh: TestRig = undefined;
    try fresh.build();
    defer fresh.deinit();
    try load(&fresh.board, first.written());
    try std.testing.expectEqual(@as(u8, 0x5A), fresh.board.c6.reply[0]);
    try std.testing.expectEqual(@as(u32, 6), @as(u32, @intCast(fresh.board.c6.wire.replies_sent)));
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try testSaved(&fresh.board, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
}

test "a file from another part is refused and the board is untouched" {
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    rig.board.c6.reply = .{0x5A};
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try testSaved(&rig.board, &bytes);

    var other: TestRig = undefined;
    try other.build();
    defer other.deinit();
    other.board.part = .ra8p1;
    const before = other.board.c6.reply[0];
    try std.testing.expectError(error.WrongPart, load(&other.board, bytes.written()));
    try std.testing.expectEqual(before, other.board.c6.reply[0]);
}

test "a file without a part section is refused" {
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try file.writeHeader(&bytes.writer);
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    try std.testing.expectError(error.Missing, load(&rig.board, bytes.written()));
}

const test_sole_m33: Machine = .{
    .name = "sole-m33",
    .label = "SOLE-M33",
    .cores = .{
        .primary = chip.core.machine.core.cortexM33(.{
            .security = false,
            .fpu = .single,
            .systicks = 1,
        }),
    },
    .part = .ra8d2,
};

const test_sole_m85: Machine = .{
    .name = "sole-m85",
    .label = "SOLE-M85",
    .cores = .{
        .primary = chip.core.machine.core.cortexM85(.{
            .security = true,
            .fpu = .double,
            .systicks = 2,
        }),
    },
    .part = .ra8d2,
};

test "shipped and custom machines encode named part tags" {
    var d2: TestRig = undefined;
    try d2.build();
    defer d2.deinit();
    var d2_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer d2_bytes.deinit();
    try testSaved(&d2.board, &d2_bytes);
    const d2_part = (try file.Reader.find(d2_bytes.written(), .part)).?;
    try std.testing.expectEqualSlices(u8, &([_]u8{named_part_tag} ++ "ra8d2".*), d2_part.payload);

    d2.board.part = .ra8p1;
    var p1_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer p1_bytes.deinit();
    try testSaved(&d2.board, &p1_bytes);
    const p1_part = (try file.Reader.find(p1_bytes.written(), .part)).?;
    try std.testing.expectEqualSlices(u8, &([_]u8{named_part_tag} ++ "ra8p1".*), p1_part.payload);

    var m33: TestRig = undefined;
    try m33.build();
    defer m33.deinit();
    m33.board.machine = &test_sole_m33;
    m33.board.c6.reply = .{0x77};
    var m33_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer m33_bytes.deinit();
    try testSaved(&m33.board, &m33_bytes);
    const m33_part = (try file.Reader.find(m33_bytes.written(), .part)).?;
    try std.testing.expectEqualSlices(u8, &([_]u8{named_part_tag} ++ "sole-m33".*), m33_part.payload);

    var m33_fresh: TestRig = undefined;
    try m33_fresh.build();
    defer m33_fresh.deinit();
    m33_fresh.board.machine = &test_sole_m33;
    try load(&m33_fresh.board, m33_bytes.written());
    try std.testing.expectEqual(@as(u8, 0x77), m33_fresh.board.c6.reply[0]);

    // Cross-target refusal in every direction before mutating board state.
    d2.board.part = .ra8d2;
    d2.board.c6.reply = .{0x11};
    try std.testing.expectError(error.WrongPart, load(&d2.board, m33_bytes.written()));
    try std.testing.expectEqual(@as(u8, 0x11), d2.board.c6.reply[0]);

    m33_fresh.board.c6.reply = .{0x22};
    try std.testing.expectError(error.WrongPart, load(&m33_fresh.board, d2_bytes.written()));
    try std.testing.expectEqual(@as(u8, 0x22), m33_fresh.board.c6.reply[0]);

    var m85: TestRig = undefined;
    try m85.build();
    defer m85.deinit();
    m85.board.machine = &test_sole_m85;
    m85.board.c6.reply = .{0x33};
    try std.testing.expectError(error.WrongPart, load(&m85.board, m33_bytes.written()));
    try std.testing.expectEqual(@as(u8, 0x33), m85.board.c6.reply[0]);
}

fn testAllocRig() !*TestRig {
    const rig = try std.testing.allocator.create(TestRig);
    errdefer std.testing.allocator.destroy(rig);
    try rig.build();
    return rig;
}

fn testFreeRig(rig: *TestRig) void {
    rig.deinit();
    std.testing.allocator.destroy(rig);
}

test "ra8e1 snapshot encodes machine name and refuses WrongPart across targets" {
    var e1_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer e1_bytes.deinit();
    {
        const e1 = try testAllocRig();
        defer testFreeRig(e1);
        e1.board.machine = &catalog.ra8e1;
        e1.board.fcache.flwt = 4;
        try testSaved(&e1.board, &e1_bytes);
        const e1_part = (try file.Reader.find(e1_bytes.written(), .part)).?;
        try std.testing.expectEqualSlices(u8, &([_]u8{named_part_tag} ++ "ra8e1".*), e1_part.payload);
    }

    {
        const e1_fresh = try testAllocRig();
        defer testFreeRig(e1_fresh);
        e1_fresh.board.machine = &catalog.ra8e1;
        try load(&e1_fresh.board, e1_bytes.written());
        try std.testing.expectEqual(@as(u8, 4), e1_fresh.board.fcache.flwt);
    }

    const mismatched = [_]*const Machine{
        &catalog.ra8d2,
        &catalog.ra8p1,
        &catalog.cortex_m33,
        &catalog.cortex_m85,
    };
    for (mismatched) |other| {
        const rig = try testAllocRig();
        defer testFreeRig(rig);
        rig.board.machine = other;
        rig.board.part = other.part;
        rig.board.fcache.flwt = 2;
        try std.testing.expectError(error.WrongPart, load(&rig.board, e1_bytes.written()));
        try std.testing.expectEqual(@as(u8, 2), rig.board.fcache.flwt);

        var other_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer other_bytes.deinit();
        try testSaved(&rig.board, &other_bytes);

        const e1_target = try testAllocRig();
        defer testFreeRig(e1_target);
        e1_target.board.machine = &catalog.ra8e1;
        e1_target.board.fcache.flwt = 1;
        try std.testing.expectError(error.WrongPart, load(&e1_target.board, other_bytes.written()));
        try std.testing.expectEqual(@as(u8, 1), e1_target.board.fcache.flwt);
    }
}
