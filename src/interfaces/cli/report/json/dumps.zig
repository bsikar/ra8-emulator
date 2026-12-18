//! The `dumps` object of `--report json` (RA8EMU-381): the `--dump-sym`
//! globals, `--dump-regs` and `--dump-mem` words, the same reads
//! report/dumps.zig and src/session/mem_dump.zig print. A symbol the images do
//! not carry or a word the core will not read is null, never a number
//! nothing measured. The `--dump-sd` block and the `--watch` log follow
//! (RA8EMU-391, json_sd.zig and json_watched.zig).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const cli = @import("../../cli.zig");
const cli_mod = @import("../../cli.zig");
const elf = @import("ra8_board").image.elf;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
pub const json_regs = @import("regs.zig");
const json_run = @import("run.zig");
pub const json_sd = @import("sd.zig");
pub const json_watched = @import("watched.zig");
const mem_dump = @import("ra8_session").mem_dump;
const place = @import("ra8_session").place;
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const registers = @import("ra8_session").registers;
const report_dumps = @import("../dumps.zig");
const symbols = @import("ra8_session").symbols;
const test_board = @import("test_board.zig");
const watchpoint = @import("ra8_session").watchpoint;

/// What the dumps read from: the registers and memory as the run left them,
/// the image and the flags that asked. A `--cpu zig` run hands over its own
/// core's registers and store (RA8EMU-579, RA8EMU-580).
pub const Dumps = struct {
    registers: json_regs.Reader,
    memory: Guest,
    image: elf.Image,
    options: *const cli.Options,
    /// Reads the `--ns` image again for its symbols.
    io: std.Io,
    /// The `--watch` log as the run left it, null when nothing was watched.
    watched: ?watchpoint.Watched = null,
};

/// The `dumps` object, or null when nothing was handed over to read.
pub fn section(j: anytype, board: *Board, found: ?*const Dumps) !void {
    const of = found orelse return j.field("dumps", null);
    try j.open("dumps", '{');
    try globals(j, of);
    try regs(j, of.registers, of.memory, of.options.dump_regs);
    try memory(j, of.memory, of.image, of.options.memDumps());
    try json_sd.block(j, board, of.options.dump_sd);
    try json_watched.log(j, of.image, of.options.watch_place, if (of.watched) |*one| one else null);
    try j.close('}');
}

/// One row per `--dump-sym` name, looked up in the `--ns` image too.
fn globals(j: anytype, of: *const Dumps) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var images: [2]elf.Image = .{ of.image, undefined };
    var count: usize = 1;
    if (of.options.dumps().len != 0) {
        if (try report_dumps.nonSecure(arena.allocator(), of.io, of.options.*)) |second| {
            images[1] = second;
            count = 2;
        }
    }
    try j.open("symbols", '[');
    for (of.options.dumps()) |name| {
        const address = symbols.addressInAny(images[0..count], name);
        const value: ?u32 = if (address) |at| of.memory.readWord(at) catch null else null;
        try j.open(null, '{');
        try j.field("name", name);
        try j.field("address", address);
        try j.field("value", value);
        try j.close('}');
    }
    try j.close(']');
}

fn regs(j: anytype, from: json_regs.Reader, guest: Guest, asked: bool) !void {
    if (!asked) return j.field("registers", null);
    try j.open("registers", '{');
    for (registers.dumped) |named| {
        try j.field(named.name, from.register(named.which));
    }
    const sp: ?u32 = from.register(.sp);
    try j.open("stack", '[');
    for (0..registers.limits.stack_words) |index| {
        const value: ?u32 = if (sp) |base| guest.readWord(registers.stackWord(base, index)) catch null else null;
        try j.field(null, value);
    }
    try j.close(']');
    try j.close('}');
}

/// `memory` is the first `--dump-mem` place, as it always was, so a
/// one-place report reads the same. Two or more places also list every one
/// in order under `memory_places` (RA8EMU-488).
fn memory(j: anytype, core: Guest, image: elf.Image, asks: []const mem_dump.Ask) !void {
    if (asks.len == 0) return j.field("memory", null);
    try placeObject(j, "memory", core, image, asks[0].spec, asks[0].words);
    if (asks.len < 2) return;
    try j.open("memory_places", '[');
    for (asks) |ask| {
        try placeObject(j, null, core, image, ask.spec, ask.words);
    }
    try j.close(']');
}

fn placeObject(j: anytype, key: ?[]const u8, core: Guest, image: elf.Image, named: []const u8, asked: ?u32) !void {
    try j.open(key, '{');
    try j.field("place", named);
    const at = mem_dump.resolve(core, image, named) catch |err| {
        try j.field("address", null);
        try j.field("error", @errorName(err));
        try j.open("words", '[');
        try j.close(']');
        return j.close('}');
    };
    try j.field("address", at);
    try j.field("error", null);
    try j.open("words", '[');
    for (0..place.words(asked)) |step| {
        const index: u32 = @intCast(step);
        const value: ?u32 = core.readWord(at +% index * 4) catch null;
        try j.field(null, value);
    }
    try j.close(']');
    try j.close('}');
}

const Fixture = test_board.Fixture;
const json_dumps = json_run.json_dumps;
const Regs = ra8_chip.core.cpu.regs.Regs;
const Options = cli_mod.Options;
const Value = std.json.Value;

const sram_base_addr: u32 = ra8_chip.core.memmap.sram_base;

fn render(
    board: *ra8_board.board.Board,
    dumps: ?*const json_dumps.Dumps,
    buf: *std.Io.Writer.Allocating,
) !std.json.Parsed(
    Value,
) {
    try json_run.document(&buf.writer, board, .{ .engine = "zig", .elapsed = 1, .dumps = dumps });
    return std.json.parseFromSlice(Value, std.testing.allocator, buf.written(), .{});
}

test "a run with no core handed over writes null" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, null, &buf);
    defer doc.deinit();
    try std.testing.expect(doc.value.object.get("dumps").? == .null);
}

test "nothing asked writes an empty list and nulls" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const cpu_regs: Regs = .{};
    const options = Options{ .path = "unused.elf" };
    const of = json_dumps.Dumps{
        .registers = .{ .zig = &cpu_regs },
        .memory = fix.memory(),
        .image = undefined,
        .options = &options,
        .io = std.testing.io,
    };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &of, &buf);
    defer doc.deinit();
    const dumps = doc.value.object.get("dumps").?.object;
    try std.testing.expectEqual(@as(usize, 0), dumps.get("symbols").?.array.items.len);
    try std.testing.expect(dumps.get("registers").? == .null);
    try std.testing.expect(dumps.get("memory").? == .null);
}

test "registers and mem_obj words read off the core" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const core = fix.memory();
    try core.writeWord(sram_base_addr, 0x11223344);
    try core.writeWord(sram_base_addr + 4, 0x55667788);
    var file: Regs = .{};
    file.set(0, 42);
    file.setSp(sram_base_addr);
    var spec_buf: [16]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buf, "0x{X}", .{sram_base_addr});
    var options = Options{ .path = "unused.elf", .dump_regs = true, .dump_mem_count = 1 };
    options.dump_mem[0] = .{ .spec = spec, .words = 2 };
    const of = json_dumps.Dumps{
        .registers = .{ .zig = &file },
        .memory = core,
        .image = undefined,
        .options = &options,
        .io = std.testing.io,
    };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &of, &buf);
    defer doc.deinit();
    const dumps = doc.value.object.get("dumps").?.object;
    const cpu_regs = dumps.get("registers").?.object;
    try std.testing.expectEqual(@as(i64, 42), cpu_regs.get("r0").?.integer);
    try std.testing.expectEqual(@as(i64, 0x11223344), cpu_regs.get("stack").?.array.items[0].integer);
    const mem_obj = dumps.get("memory").?.object;
    try std.testing.expectEqual(@as(i64, sram_base_addr), mem_obj.get("address").?.integer);
    try std.testing.expect(mem_obj.get("error").? == .null);
    const words = mem_obj.get("words").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), words.len);
    try std.testing.expectEqual(@as(i64, 0x55667788), words[1].integer);
}

test "two --dump-mem places keep mem_obj as the first and list both in order" {
    var fix: Fixture = undefined;
    try fix.open();
    defer fix.close();
    const core = fix.memory();
    const cpu_regs: Regs = .{};
    try core.writeWord(sram_base_addr, 0xAAAA0001);
    try core.writeWord(sram_base_addr + 0x40, 0xBBBB0002);
    var first_buf: [16]u8 = undefined;
    var second_buf: [16]u8 = undefined;
    const first = try std.fmt.bufPrint(&first_buf, "0x{X}", .{sram_base_addr + 0x40});
    const second = try std.fmt.bufPrint(&second_buf, "0x{X}", .{sram_base_addr});
    var options = Options{ .path = "unused.elf" };
    options.dump_mem[0] = .{ .spec = first, .words = 1 };
    options.dump_mem[1] = .{ .spec = second, .words = 1 };
    options.dump_mem_count = 2;
    const of = json_dumps.Dumps{
        .registers = .{ .zig = &cpu_regs },
        .memory = core,
        .image = undefined,
        .options = &options,
        .io = std.testing.io,
    };
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const doc = try render(&fix.board, &of, &buf);
    defer doc.deinit();
    const dumps = doc.value.object.get("dumps").?.object;
    const mem_obj = dumps.get("memory").?.object;
    try std.testing.expectEqual(@as(i64, sram_base_addr + 0x40), mem_obj.get("address").?.integer);
    const places = dumps.get("memory_places").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), places.len);
    try std.testing.expectEqual(@as(i64, 0xBBBB0002), places[0].object.get("words").?.array.items[0].integer);
    try std.testing.expectEqual(@as(i64, 0xAAAA0001), places[1].object.get("words").?.array.items[0].integer);
}

test {
    _ = json_regs;
    _ = json_sd;
    _ = json_watched;
}
