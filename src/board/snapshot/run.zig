//! Whole guest runs restored by preparation followed by a non-failing commit.
//! Each core has a CPU section; CPU1's owned memory has a separate section.
const std = @import("std");

const Board = @import("../board.zig").Board;
const board_snap = @import("board.zig");
const bus = @import("ra8_chip").core.cpu.bus;
const cpu = @import("ra8_chip").core.cpu.snapshot;
const Cpu = @import("ra8_chip").core.cpu.cpu.Cpu;
pub const fields = @import("ra8_snapshot").fields;
pub const file = @import("ra8_snapshot").file;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const machine_mod = @import("ra8_chip").core.machine;
const memory = @import("memory.zig");
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("../wiring.zig");

pub const Error = file.Error || memory.Error || cpu.Error || board_snap.Error || error{ImageMismatch};
pub const Identity = [2]?[16]u8;

/// Which parts of a run a save writes or a preparation stages. A file
/// without its memory sections holds only what lives beside guest memory
/// (a reverse window's per-slot state); one prepared without its board
/// leaves the live board untouched.
pub const Parts = struct { memory: bool = true, board: bool = true };

pub fn imageIdentity(bytes: []const u8) [16]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &hash, .{});
    return hash[0..16].*;
}

pub fn save(writer: anytype, store: *const Store, cores: []const *const Cpu, board: anytype) !void {
    try savePair(writer, &.{store}, cores, board, @splat(null));
}

pub fn savePair(
    writer: anytype,
    stores: []const *const Store,
    cores: []const *const Cpu,
    board: anytype,
    identity: Identity,
) !void {
    return savePairMode(writer, stores, cores, board, identity, false, .{});
}

pub fn savePairAttached(
    writer: anytype,
    stores: []const *const Store,
    cores: []const *const Cpu,
    board: anytype,
    identity: Identity,
) !void {
    return savePairMode(writer, stores, cores, board, identity, true, .{});
}

/// An attached save of only the parts asked for; the board is always written.
pub fn savePairParts(
    writer: anytype,
    stores: []const *const Store,
    cores: []const *const Cpu,
    board: anytype,
    identity: Identity,
    parts: Parts,
) !void {
    return savePairMode(writer, stores, cores, board, identity, true, parts);
}

fn savePairMode(
    writer: anytype,
    stores: []const *const Store,
    cores: []const *const Cpu,
    board: anytype,
    identity: Identity,
    owned: bool,
    parts: Parts,
) !void {
    if (stores.len == 0 or stores.len > 2 or cores.len == 0 or cores.len > 2) return error.BadValue;
    try file.writeHeader(writer);
    if (owned) try board_snap.saveAttached(board, writer) else try board_snap.save(board, writer);
    if (parts.memory) {
        for (stores, 0..) |store, index| {
            try memory.saveAs(store, if (index == 0) .memory else .second_memory, writer);
        }
    } else try memory.saveFabric(stores[0], writer);
    try saveCores(writer, cores, identity);
}

/// The cores' own sections and the image identity that follows them.
pub fn saveCores(writer: anytype, cores: []const *const Cpu, identity: Identity) !void {
    for (cores, 0..) |core, index| {
        try cpu.save(core, @intCast(index), writer);
    }
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.write(&counter.writer, identity);
    try file.writeSectionHeader(writer, .image, counter.fullCount());
    try fields.write(writer, identity);
}

pub fn check(bytes: []const u8, board: anytype) !void {
    try board_snap.machineOf(board_snap.boardDesc(board), bytes);
    _ = try file.Reader.find(bytes, .memory) orelse return Error.Missing;
}

pub fn checkImage(bytes: []const u8, expected: Identity) !void {
    const section = try file.Reader.find(bytes, .image) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    const identity = try fields.read(Identity, &cursor);
    if (!cursor.done()) return Error.BadValue;
    for (identity, expected) |got, wanted| {
        if (wanted) |hash| if (got == null or !std.mem.eql(u8, &hash, &got.?)) return Error.ImageMismatch;
    }
}

pub fn Prepared(comptime B: type) type {
    return struct {
        board: ?board_snap.Prepared(B),
        memories: [2]?memory.Prepared = @splat(null),
        /// The fabric state a preparation without memory puts back.
        fabric: ?memory.FabricState = null,
        cores: [2]Cpu = undefined,
        count: usize = 0,

        pub fn deinit(self: *@This()) void {
            for (&self.memories) |*held| if (held.*) |*one| one.deinit();
            if (self.board) |*held| held.deinit();
        }

        pub fn commit(self: *@This(), stores: []const *Store, cores: []const *Cpu, board: *B) void {
            if (self.board) |*held| held.commit(board);
            for (stores, 0..) |store, index| if (self.memories[index]) |*one| one.commit(store);
            if (@hasField(B, "tcm") and stores.len > 0) {
                const pset = board_snap.boardDesc(board).memory.resolvedPeripherals();
                if (pset == .ra8_dual or pset == .ra8e1) board.tcm.syncEnabled(stores[0]);
            }
            if (self.fabric) |state| memory.commitFabric(stores[0], state);
            for (cores, 0..) |core, index| {
                core.* = self.cores[index];
                cpu.afterRestore(core);
            }
        }
    };
}

pub fn prepare(
    bytes: []const u8,
    stores: []const *Store,
    cores: []const *Cpu,
    board: anytype,
    identity: Identity,
) !Prepared(@TypeOf(board.*)) {
    return prepareMode(bytes, stores, cores, board, identity, false, .{});
}

pub fn prepareAttached(
    bytes: []const u8,
    stores: []const *Store,
    cores: []const *Cpu,
    board: anytype,
    identity: Identity,
) !Prepared(@TypeOf(board.*)) {
    return prepareMode(bytes, stores, cores, board, identity, true, .{});
}

/// An attached preparation of only the parts asked for: a part left out
/// is neither read from `bytes` nor changed by the commit.
pub fn prepareParts(
    bytes: []const u8,
    stores: []const *Store,
    cores: []const *Cpu,
    board: anytype,
    identity: Identity,
    parts: Parts,
) !Prepared(@TypeOf(board.*)) {
    return prepareMode(bytes, stores, cores, board, identity, true, parts);
}

fn prepareMode(
    bytes: []const u8,
    stores: []const *Store,
    cores: []const *Cpu,
    board: anytype,
    identity: Identity,
    owned: bool,
    parts: Parts,
) !Prepared(@TypeOf(board.*)) {
    if (stores.len == 0 or stores.len > 2 or cores.len == 0 or cores.len > 2) return Error.BadValue;
    if (parts.memory) try check(bytes, board) else try board_snap.machineOf(board_snap.boardDesc(board), bytes);
    try checkImage(bytes, identity);
    var memories = try prepareMemories(bytes, stores, parts.memory);
    errdefer deinitMemories(&memories);
    // The fabric check can refuse, so it runs before the board is staged.
    const fabric = if (parts.memory) null else try memory.prepareFabric(stores[0], bytes);
    var prepared = Prepared(@TypeOf(board.*)){
        .board = try prepareBoardPart(board, bytes, owned, parts.board),
        .memories = memories,
        .fabric = fabric,
        .count = cores.len,
    };
    errdefer if (prepared.board) |*held| held.deinit();
    for (cores, 0..) |core, index| {
        prepared.cores[index] = try cpu.prepare(core, @intCast(index), bytes);
    }
    return prepared;
}

fn prepareMemories(bytes: []const u8, stores: []const *Store, include: bool) ![2]?memory.Prepared {
    var memories: [2]?memory.Prepared = @splat(null);
    errdefer deinitMemories(&memories);
    if (!include) return memories;
    for (stores, 0..) |store, index| {
        const kind: file.Kind = if (index == 0) .memory else .second_memory;
        const section = try file.Reader.find(bytes, kind) orelse return Error.Missing;
        memories[index] = try memory.prepare(store, section.payload);
    }
    return memories;
}

fn deinitMemories(memories: *[2]?memory.Prepared) void {
    for (memories) |*held| {
        if (held.*) |*one| one.deinit();
    }
}

fn prepareBoardPart(
    board: anytype,
    bytes: []const u8,
    owned: bool,
    include: bool,
) !?board_snap.Prepared(@TypeOf(board.*)) {
    if (!include) return null;
    return if (owned) try board_snap.prepareAttached(board, bytes) else try board_snap.prepare(board, bytes);
}

pub fn load(bytes: []const u8, store: *Store, cores: []const *Cpu, board: anytype) !void {
    var staged = try prepare(bytes, &.{store}, cores, board, @splat(null));
    defer staged.deinit();
    staged.commit(&.{store}, cores, board);
}

const test_word_at: u32 = 0x2200_0040;

const TestRam = struct {
    const base: u32 = 0x2000_0000;
    const code: u32 = base + 0x100;
    const handler: u32 = base + 0x180;
    const msp_top: u32 = base + 0x400;
    const scs: u32 = 0xE000_E000;
    const scs_ns: u32 = 0xE002_E000;

    bytes: [0x400]u8 = @splat(0),
    scs_page: [0x1000]u8 = @splat(0),
    scs_ns_page: [0x1000]u8 = @splat(0),

    fn view(self: *TestRam) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *TestRam, address: u32, len: usize) bus.Error![]u8 {
        if (address >= scs and address - scs + len <= self.scs_page.len) return self.scs_page[address - scs ..][0..len];
        if (address >= scs_ns and address - scs_ns + len <= self.scs_ns_page.len) {
            return self.scs_ns_page[address - scs_ns ..][0..len];
        }
        if (address < base or address - base + len > self.bytes.len) return bus.Error.Unmapped;
        return self.bytes[address - base ..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *TestRam = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.slot(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        const self: *TestRam = @ptrCast(@alignCast(ctx));
        @memcpy(try self.slot(address, from.len), from);
    }

    fn putWord(self: *TestRam, address: u32, value: u32) void {
        std.mem.writeInt(u32, (self.slot(address, 4) catch |err| @panic(@errorName(err)))[0..4], value, .little);
    }

    fn boot(self: *TestRam) !Cpu {
        self.putWord(base, msp_top);
        self.putWord(base + 4, code | 1);
        self.putWord(base + 11 * 4, handler | 1);
        var core: Cpu = .{ .bus = self.view() };
        try core.reset(base);
        core.fp.cpacr = 0x00F0_0000;
        return core;
    }
};

fn testAttachBoard(board: *Board, core: Guest) !void {
    try wiring.attachBlocks(board, core);
    try wiring.primeWindows(board, core, wiring.cpu0Windows(board));
}

/// A store and the board attached to it, built in place so the board's
/// wiring points at this rig and not at a copy.
const TestRig = struct {
    store: Store,
    board: Board,

    fn build(rig: *TestRig) !void {
        rig.store = try Store.init(null);
        errdefer rig.store.deinit();
        rig.board = Board.init(std.testing.allocator);
        errdefer rig.board.deinit();
        try testAttachBoard(&rig.board, .{ .store = &rig.store });
    }

    fn deinit(rig: *TestRig) void {
        rig.board.deinit();
        rig.store.deinit();
    }
};

fn testSaved(rig: *const TestRig, cores: []const *const Cpu, list: *std.Io.Writer.Allocating) !void {
    try save(&list.writer, &rig.store, cores, &rig.board);
}

test "a whole run loaded into a fresh one saves the same bytes" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    try rig.store.write(.none, test_word_at, &.{0x7E});
    rig.board.c6.reply = .{0x5A};
    var zero = try ram.boot();
    var one = try ram.boot();
    zero.regs.low[4] = 0x1234_5678;
    one.regs.low[4] = 0x0BAD_F00D;
    var first = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer first.deinit();
    try testSaved(&rig, &.{ &zero, &one }, &first);

    var fresh: TestRig = undefined;
    try fresh.build();
    defer fresh.deinit();
    var fresh_zero = try ram.boot();
    var fresh_one = try ram.boot();
    try load(first.written(), &fresh.store, &.{ &fresh_zero, &fresh_one }, &fresh.board);
    try std.testing.expectEqual(@as(u8, 0x7E), fresh.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), fresh_zero.regs.low[4]);
    try std.testing.expectEqual(@as(u32, 0x0BAD_F00D), fresh_one.regs.low[4]);
    var second = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer second.deinit();
    try testSaved(&fresh, &.{ &fresh_zero, &fresh_one }, &second);
    try std.testing.expectEqualSlices(u8, first.written(), second.written());
}

test "another part's file is refused before anything changes" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    try rig.store.write(.none, test_word_at, &.{0x7E});
    var zero = try ram.boot();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try testSaved(&rig, &.{&zero}, &bytes);

    var other: TestRig = undefined;
    try other.build();
    defer other.deinit();
    other.board.part = .ra8p1;
    var other_zero = try ram.boot();
    other_zero.regs.low[4] = 0x4444_4444;
    try std.testing.expectError(error.WrongPart, load(bytes.written(), &other.store, &.{&other_zero}, &other.board));
    try std.testing.expectEqual(@as(u8, 0), other.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u32, 0x4444_4444), other_zero.regs.low[4]);
}

test "a file without a core it is asked for is refused" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    var zero = try ram.boot();
    var bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer bytes.deinit();
    try testSaved(&rig, &.{&zero}, &bytes);

    var fresh: TestRig = undefined;
    try fresh.build();
    defer fresh.deinit();
    var fresh_zero = try ram.boot();
    var fresh_one = try ram.boot();
    try std.testing.expectError(
        error.Missing,
        load(bytes.written(), &fresh.store, &.{ &fresh_zero, &fresh_one }, &fresh.board),
    );
}

test "a save with every part is the attached whole-run save, byte for byte" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    var zero = try ram.boot();
    var whole = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer whole.deinit();
    try savePairAttached(&whole.writer, &.{&rig.store}, &.{&zero}, &rig.board, @splat(null));
    var parts = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer parts.deinit();
    try savePairParts(&parts.writer, &.{&rig.store}, &.{&zero}, &rig.board, @splat(null), .{});
    try std.testing.expectEqualSlices(u8, whole.written(), parts.written());
}

test "a save without memory carries the fabric section and no memory section" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    var zero = try ram.boot();
    var side = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer side.deinit();
    try savePairParts(&side.writer, &.{&rig.store}, &.{&zero}, &rig.board, @splat(null), .{ .memory = false });
    try std.testing.expect(try file.Reader.find(side.written(), .memory) == null);
    try std.testing.expect(try file.Reader.find(side.written(), .fabric) != null);
    try std.testing.expect(try file.Reader.find(side.written(), .cpu) != null);
}

test "loading without memory or board changes the cores alone" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    try rig.store.write(.none, test_word_at, &.{0x7E});
    rig.board.c6.reply = .{0x5A};
    var zero = try ram.boot();
    zero.regs.low[4] = 0x1234_5678;
    var side = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer side.deinit();
    try savePairParts(&side.writer, &.{&rig.store}, &.{&zero}, &rig.board, @splat(null), .{ .memory = false });

    var fresh: TestRig = undefined;
    try fresh.build();
    defer fresh.deinit();
    fresh.board.c6.reply = .{0x11};
    var fresh_zero = try ram.boot();
    var staged = try prepareParts(
        side.written(),
        &.{&fresh.store},
        &.{&fresh_zero},
        &fresh.board,
        @splat(null),
        .{ .memory = false, .board = false },
    );
    defer staged.deinit();
    staged.commit(&.{&fresh.store}, &.{&fresh_zero}, &fresh.board);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), fresh_zero.regs.low[4]);
    try std.testing.expectEqual(@as(u8, 0), fresh.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u8, 0x11), fresh.board.c6.reply[0]);
}

test "a whole file without a fabric section is refused for a memory-less load" {
    var ram: TestRam = .{};
    var rig: TestRig = undefined;
    try rig.build();
    defer rig.deinit();
    var zero = try ram.boot();
    var whole = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer whole.deinit();
    try savePairAttached(&whole.writer, &.{&rig.store}, &.{&zero}, &rig.board, @splat(null));
    try std.testing.expectError(
        error.Missing,
        prepareParts(whole.written(), &.{&rig.store}, &.{&zero}, &rig.board, @splat(null), .{ .memory = false }),
    );
}

const test_sole_m33: machine_mod.Machine = .{
    .name = "sole-m33",
    .label = "SOLE-M33",
    .cores = .{
        .primary = machine_mod.core.cortexM33(.{
            .security = false,
            .fpu = .single,
            .systicks = 1,
        }),
    },
    .part = .ra8d2,
};

const test_sole_m85: machine_mod.Machine = .{
    .name = "sole-m85",
    .label = "SOLE-M85",
    .cores = .{
        .primary = machine_mod.core.cortexM85(.{
            .security = true,
            .fpu = .double,
            .systicks = 2,
        }),
    },
    .part = .ra8d2,
};

test "single-core run snapshots round-trip and refuse cross-machine loads before mutating state" {
    var ram: TestRam = .{};
    var m33: TestRig = undefined;
    try m33.build();
    defer m33.deinit();
    m33.board.machine = &test_sole_m33;
    try m33.store.write(.none, test_word_at, &.{0xAB});
    var cpu_m33 = try ram.boot();
    cpu_m33.regs.low[4] = 0x55AA_1122;
    var m33_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer m33_bytes.deinit();
    try testSaved(&m33, &.{&cpu_m33}, &m33_bytes);

    var m33_dest: TestRig = undefined;
    try m33_dest.build();
    defer m33_dest.deinit();
    m33_dest.board.machine = &test_sole_m33;
    var dest_cpu = try ram.boot();
    try load(m33_bytes.written(), &m33_dest.store, &.{&dest_cpu}, &m33_dest.board);
    try std.testing.expectEqual(@as(u8, 0xAB), m33_dest.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u32, 0x55AA_1122), dest_cpu.regs.low[4]);

    var d2: TestRig = undefined;
    try d2.build();
    defer d2.deinit();
    var d2_cpu = try ram.boot();
    d2_cpu.regs.low[4] = 0x9999_8888;
    try std.testing.expectError(error.WrongPart, load(m33_bytes.written(), &d2.store, &.{&d2_cpu}, &d2.board));
    try std.testing.expectEqual(@as(u8, 0), d2.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u32, 0x9999_8888), d2_cpu.regs.low[4]);

    var m85: TestRig = undefined;
    try m85.build();
    defer m85.deinit();
    m85.board.machine = &test_sole_m85;
    var m85_cpu = try ram.boot();
    m85_cpu.regs.low[4] = 0x7777_6666;
    try std.testing.expectError(error.WrongPart, load(m33_bytes.written(), &m85.store, &.{&m85_cpu}, &m85.board));
    try std.testing.expectEqual(@as(u8, 0), m85.store.span(test_word_at, 4).?[0]);
    try std.testing.expectEqual(@as(u32, 0x7777_6666), m85_cpu.regs.low[4]);
}
