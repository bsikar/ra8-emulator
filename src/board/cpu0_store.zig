//! CPU0's memory for a `--cpu zig` run: the Zig core's own store backed by
//! the machine description's `MemoryMap` (RA8EMU-580, RA8EMU-1343).
const std = @import("std");

const backing = @import("external/backing.zig");
const Board = @import("board.zig").Board;
const cpuid = @import("ra8_chip").periph.cpuid;
const elf = @import("image/elf.zig");
const external = @import("external/memory.zig");
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const loader = @import("ra8_chip").core.cpu.memory.load;
const memmap = @import("ra8_chip").core.memmap;
const read_image = @import("image/load.zig");
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("wiring.zig");

pub const Cpu0 = struct {
    /// Null until `attachStore` makes it.
    store: ?Store = null,
    /// The board's SDRAM and fabric behind the store's external port.
    external: ?backing.Backing = null,

    /// Put CPU0 on a store of its own: the board's blocks, its windows, then
    /// the image. Returns the bytes the image wrote, for the opening line.
    pub fn attachStore(self: *Cpu0, board: *Board, image: elf.Image) !u32 {
        errdefer self.close();
        const mem_desc = board.desc().memory;
        self.store = try Store.initFor(null, mem_desc);
        if (mem_desc.has_external) {
            const layout = try external.Layout.init(board.external_memory);
            self.external = try backing.Backing.init(layout, board.nor.window());
            var port = self.external.?.port();
            if (mem_desc.resolvedPeripherals() == .ra8_dual) {
                port.sdram_gate = board.sdram.gate();
                port.xip_decrypt = board.cipher.xipDecrypt();
            }
            self.store.?.attachExternal(port);
        }
        const memory = self.own();
        try wiring.attachBlocks(board, memory);
        try wiring.primeWindows(board, memory, wiring.cpu0Windows(board));
        const loaded = try read_image.readFor(image, mem_desc);
        return loader.image(memory, loaded.image());
    }

    /// The store, once `attachStore` has made it.
    pub fn own(self: *Cpu0) Guest {
        return .{ .store = &self.store.? };
    }

    /// Load a second image (the `--ns` half) into the store, if there is one.
    pub fn load(self: *Cpu0, image: elf.Image) !void {
        const held = &(self.store orelse return);
        const loaded = try read_image.readFor(image, held.map_desc);
        _ = try loader.image(.{ .store = held }, loaded.image());
    }

    pub fn close(self: *Cpu0) void {
        if (self.store) |*held| held.deinit();
        self.store = null;
        if (self.external) |*held| held.deinit();
        self.external = null;
    }
};

const test_page: usize = 0x1000;
const test_vectors: u32 = memmap.mram_base;
const test_stack: u32 = memmap.sram_base + 0x800;

/// One executable PT_LOAD segment in code MRAM, where a real image loads:
/// SP, reset, then B . at +8.
fn testImage() [test_page * 2]u8 {
    var file: [test_page * 2]u8 align(@alignOf(elf.Header)) = @splat(0);
    const head: *elf.Header = @ptrCast(@alignCast(&file[0]));
    head.* = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = test_vectors + 9,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const header: *elf.ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(elf.Header)]));
    header.* = .{
        .p_type = elf.pt_load,
        .p_offset = test_page,
        .p_vaddr = test_vectors,
        .p_paddr = test_vectors,
        .p_filesz = 0xC,
        .p_memsz = 0xC,
        .p_flags = 5,
        .p_align = 4,
    };
    std.mem.writeInt(u32, file[test_page..][0..4], test_stack, .little);
    std.mem.writeInt(u32, file[test_page + 4 ..][0..4], test_vectors + 9, .little);
    std.mem.writeInt(u16, file[test_page + 8 ..][0..2], 0xE7FE, .little);
    return file;
}

test "a single-core zig run loads CPU0 into its own store" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var file = testImage();
    var cpu0: Cpu0 = .{};
    defer cpu0.close();
    _ = try cpu0.attachStore(&board, try elf.Image.init(&file));
    const memory = cpu0.own();
    try std.testing.expectEqual(&cpu0.store.?, memory.store);
    try std.testing.expectEqual(test_stack, try memory.readWord(test_vectors));
    try std.testing.expectEqual(cpuid.cpu0, try memory.readWord(cpuid.address));
    // The whole option window is mapped, its last page included, with room
    // left for an image page outside memmap.
    _ = try memory.readWord(0x02E1_79F0);
    try memory.map(0x02C9_F000, 0x1000);
}

test "attachStore rolls back store allocation cleanly when external config is invalid" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.external_memory.window_cycles = 0;
    var file = testImage();
    var cpu0: Cpu0 = .{};
    defer cpu0.close();
    try std.testing.expectError(error.BadWindow, cpu0.attachStore(&board, try elf.Image.init(&file)));
    try std.testing.expect(cpu0.store == null);
    try std.testing.expect(cpu0.external == null);
}
