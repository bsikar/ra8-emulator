//! ELF32 image services.
//!
//! The C original walked the file with named byte offsets because it parsed
//! straight out of a byte buffer. Zig reads the same layout as extern structs,
//! so the offsets are the struct fields and the bounds checks are slices.
const std = @import("std");

const loaded_image = @import("ra8_chip").core.loaded_image;
const machine_memory = @import("ra8_chip").core.machine.memory;
const memmap = @import("ra8_chip").core.memmap;

pub const Error = error{
    NotElf32,
    NotLittleEndian,
    NotArm,
    Truncated,
    NoLoadableSegment,
};

pub const em_arm: u16 = 40;
pub const pt_load: u32 = 1;
pub const pf_x: u32 = 1;

pub const Header = extern struct {
    magic: [4]u8,
    class: u8,
    data: u8,
    version: u8,
    osabi: u8,
    abiversion: u8,
    pad: [7]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u32,
    e_phoff: u32,
    e_shoff: u32,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const ProgramHeader = extern struct {
    p_type: u32,
    p_offset: u32,
    p_vaddr: u32,
    p_paddr: u32,
    p_filesz: u32,
    p_memsz: u32,
    p_flags: u32,
    p_align: u32,
};

/// A load segment, in the chip's own shape (RA8EMU-1039).
pub const Segment = loaded_image.Segment;

/// An immutable view of a firmware image, the Zig shape of emu_elf_source_t.
pub const Image = struct {
    bytes: []const u8,

    pub fn init(bytes: []const u8) Error!Image {
        if (bytes.len < @sizeOf(Header)) return Error.Truncated;
        const head = std.mem.bytesAsValue(Header, bytes[0..@sizeOf(Header)]);
        if (!std.mem.eql(u8, &head.magic, "\x7fELF")) return Error.NotElf32;
        if (head.class != 1) return Error.NotElf32;
        if (head.data != 1) return Error.NotLittleEndian;
        if (head.e_machine != em_arm) return Error.NotArm;
        return .{ .bytes = bytes };
    }

    pub fn header(self: Image) *align(1) const Header {
        return std.mem.bytesAsValue(Header, self.bytes[0..@sizeOf(Header)]);
    }

    pub fn segmentCount(self: Image) u16 {
        return self.header().e_phnum;
    }

    /// One bounds-checked PT_LOAD segment, or null when the index is not one.
    pub fn loadSegment(self: Image, index: u16) ?Segment {
        const head = self.header();
        if (index >= head.e_phnum) return null;
        if (head.e_phentsize < @sizeOf(ProgramHeader)) return null;
        const start64 = @as(u64, head.e_phoff) + @as(u64, index) * @as(u64, head.e_phentsize);
        const end64 = std.math.add(u64, start64, @sizeOf(ProgramHeader)) catch return null;
        if (end64 > self.bytes.len) return null;
        const start: usize = @intCast(start64);
        const ph: *align(1) const ProgramHeader = std.mem.bytesAsValue(
            ProgramHeader,
            self.bytes[start..][0..@sizeOf(ProgramHeader)],
        );
        if (ph.p_type != pt_load or ph.p_filesz == 0) return null;
        const from64 = @as(u64, ph.p_offset);
        const to64 = from64 + @as(u64, ph.p_filesz);
        if (to64 > self.bytes.len) return null;
        return .{
            .vaddr = ph.p_vaddr,
            .paddr = ph.p_paddr,
            .flags = ph.p_flags,
            .bytes = self.bytes[@intCast(from64)..@intCast(to64)],
            .memsz = ph.p_memsz,
        };
    }

    /// Find the load segment that contains the initial stack and Thumb reset
    /// vectors. Linkers commonly keep this read-only table in a separate
    /// segment from the executable code it points to.
    pub fn vectorBase(self: Image) ?u32 {
        return self.vectorBaseFor(&machine_memory.ra8);
    }

    pub fn vectorBaseFor(self: Image, map: *const machine_memory.MemoryMap) ?u32 {
        var index: u16 = 0;
        while (index < self.segmentCount()) : (index += 1) {
            const segment = self.loadSegment(index) orelse continue;
            if (segment.bytes.len < 8 or segment.memsz < 8) continue;
            const stack_pointer = std.mem.readInt(u32, segment.bytes[0..4], .little);
            const reset_vector = std.mem.readInt(u32, segment.bytes[4..8], .little);
            if (!map.validStack(stack_pointer)) continue;
            if (!self.executableAddress(reset_vector)) continue;
            return segment.vaddr;
        }
        return null;
    }

    fn executableAddress(self: Image, reset_vector: u32) bool {
        if (reset_vector & 1 == 0) return false;
        const address = reset_vector & ~@as(u32, 1);
        var index: u16 = 0;
        while (index < self.segmentCount()) : (index += 1) {
            const segment = self.loadSegment(index) orelse continue;
            if (!segment.executable()) continue;
            const start: u64 = segment.vaddr;
            const end = start + segment.memsz;
            if (address >= start and @as(u64, address) < end) return true;
        }
        return false;
    }
};

test "rejects a file that is not a little-endian 32-bit ARM ELF" {
    var buffer = @as([@sizeOf(Header)]u8, @splat(0));
    try std.testing.expectError(Error.Truncated, Image.init(buffer[0..8]));
    try std.testing.expectError(Error.NotElf32, Image.init(&buffer));
    @memcpy(buffer[0..4], "\x7fELF");
    buffer[4] = 2;
    try std.testing.expectError(Error.NotElf32, Image.init(&buffer));
    buffer[4] = 1;
    buffer[5] = 2;
    try std.testing.expectError(Error.NotLittleEndian, Image.init(&buffer));
    buffer[5] = 1;
    try std.testing.expectError(Error.NotArm, Image.init(&buffer));
}

test "finds secure vectors before SRAM helpers and the reset code" {
    const page = 0x1000;
    var file: [page * 4]u8 align(@alignOf(Header)) = @splat(0);
    const head: *Header = @ptrCast(@alignCast(&file[0]));
    head.* = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = em_arm,
        .e_version = 1,
        .e_entry = 0x0200_0539,
        .e_phoff = @sizeOf(Header),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(Header),
        .e_phentsize = @sizeOf(ProgramHeader),
        .e_phnum = 3,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const ph: *ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(Header)]));
    ph.* = .{
        .p_type = pt_load,
        .p_offset = page,
        .p_vaddr = 0x0200_0000,
        .p_paddr = 0x0200_0000,
        .p_filesz = 16,
        .p_memsz = 32,
        .p_flags = 4,
        .p_align = 4,
    };
    const sram_ph: *ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(Header) + @sizeOf(ProgramHeader)]));
    sram_ph.* = .{
        .p_type = pt_load,
        .p_offset = page * 2,
        .p_vaddr = 0x2200_0000,
        .p_paddr = 0x2200_0000,
        .p_filesz = 16,
        .p_memsz = 32,
        .p_flags = pf_x | 4,
        .p_align = 4,
    };
    const code_ph: *ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(Header) + 2 * @sizeOf(ProgramHeader)]));
    code_ph.* = .{
        .p_type = pt_load,
        .p_offset = page * 3,
        .p_vaddr = 0x0200_0538,
        .p_paddr = 0x0200_0538,
        .p_filesz = 16,
        .p_memsz = 32,
        .p_flags = pf_x | 4,
        .p_align = 4,
    };
    std.mem.writeInt(u32, file[page..][0..4], 0x2201_0000, .little);
    std.mem.writeInt(u32, file[page + 4 ..][0..4], 0x0200_0539, .little);
    const image = try Image.init(&file);
    const segment = image.loadSegment(0).?;
    try std.testing.expectEqual(@as(u32, 0x0200_0000), segment.paddr);
    try std.testing.expectEqual(@as(usize, 16), segment.bytes.len);
    try std.testing.expect(!segment.executable());
    try std.testing.expectEqual(@as(u32, 0x0200_0000), image.vectorBase().?);
}

test "a segment whose file bytes run past the end is refused, not trusted" {
    var file: [@sizeOf(Header) + @sizeOf(ProgramHeader)]u8 align(@alignOf(Header)) = @splat(0);
    const head: *Header = @ptrCast(@alignCast(&file[0]));
    head.magic = .{ 0x7f, 'E', 'L', 'F' };
    head.class = 1;
    head.data = 1;
    head.e_machine = em_arm;
    head.e_phoff = @sizeOf(Header);
    head.e_phentsize = @sizeOf(ProgramHeader);
    head.e_phnum = 1;
    const ph: *ProgramHeader = @ptrCast(@alignCast(&file[@sizeOf(Header)]));
    ph.p_type = pt_load;
    ph.p_offset = 0;
    ph.p_filesz = 0xFFFF;
    const image = try Image.init(&file);
    try std.testing.expectEqual(@as(?Segment, null), image.loadSegment(0));
    try std.testing.expectEqual(@as(?u32, null), image.vectorBase());
    _ = memmap.ram;
}
