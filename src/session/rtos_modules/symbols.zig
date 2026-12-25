//! An RTOS module's symbols, moved to where the Module Manager loaded it
//! (RA8EMU-1141, part of RA8EMU-1084).
//!
//! A module ELF is linked at a fixed base (for example, preamble
//! and code at 0x30000), but the manager copies the code to wherever it
//! allocates, and records that address as the instance's code_start
//! (rtos_modules.modules.offset.code_start). Every code address in the ELF is then
//! off by the same amount: code_start minus the base of the ELF's
//! executable load segment. A name looked up here comes back where the
//! guest really runs it, and a guest PC maps back to the ELF's own name.
//!
//! Only code moves here. Data reached through the module's own base
//! register is a later slice of 1141, so a data symbol gives null rather
//! than an address that would be wrong.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const symbols = @import("../symbols.zig");

/// One loaded module: its ELF, where it was linked, and where it runs.
pub const Module = struct {
    image: elf.Image,
    /// The vaddr of the ELF's executable load segment.
    link_code: u32,
    /// How much of the ELF moves with it: that segment's memory size.
    link_size: u32,
    /// Where the manager placed the code (the instance's code_start).
    code_start: u32,

    /// The module `image` running at `code_start`, or null when the image
    /// has no non-empty executable load segment or placement overflows 32 bits.
    pub fn at(image: elf.Image, code_start: u32) ?Module {
        const code = codeSegment(image) orelse return null;
        if (code.memsz == 0) return null;
        if (@as(u64, code.vaddr) + code.memsz > (@as(u64, 1) << 32)) return null;
        if (@as(u64, code_start) + code.memsz > (@as(u64, 1) << 32)) return null;
        return .{ .image = image, .link_code = code.vaddr, .link_size = code.memsz, .code_start = code_start };
    }

    /// Where the guest runs the code symbol `name`, or null when the ELF
    /// does not name it or it is not in the moved segment. A Thumb
    /// function keeps its interworking bit.
    pub fn addressOf(self: Module, name: []const u8) ?u32 {
        const linked = symbols.addressOf(self.image, name) orelse return null;
        const even = linked & ~@as(u32, 1);
        if (!self.linkedCode(even)) return null;
        const relocated: u64 = @as(u64, self.code_start) + (linked - self.link_code);
        if (relocated > std.math.maxInt(u32)) return null;
        return @intCast(relocated);
    }

    /// The module function a guest address falls inside, or null when the
    /// address is outside the module's code or no sized function covers it.
    pub fn inside(self: Module, address: u32) ?symbols.Inside {
        if (address < self.code_start or address - self.code_start >= self.link_size) return null;
        const linked: u64 = @as(u64, self.link_code) + (address - self.code_start);
        if (linked > std.math.maxInt(u32)) return null;
        return symbols.inside(self.image, @intCast(linked));
    }

    fn linkedCode(self: Module, linked: u32) bool {
        return linked >= self.link_code and linked - self.link_code < self.link_size;
    }
};

/// The first executable load segment of `image`, the part the manager
/// moves as the module's code.
fn codeSegment(image: elf.Image) ?elf.Segment {
    var index: u16 = 0;
    while (index < image.segmentCount()) : (index += 1) {
        const segment = image.loadSegment(index) orelse continue;
        if (segment.flags & elf.pf_x != 0) return segment;
    }
    return null;
}

fn putBytes(buf: []u8, offset: u32, ptr: anytype) void {
    const bytes = std.mem.asBytes(ptr);
    @memcpy(buf[offset..][0..bytes.len], bytes);
}

fn buildTestModuleElf(buf: []u8, code_flags: u32, code_memsz: u32) !elf.Image {
    @memset(buf, 0);
    const strtab = "\x00mod_entry\x00mod_data\x00";
    const ph_off: u32 = @sizeOf(elf.Header);
    const sym_off: u32 = ph_off + @sizeOf(elf.ProgramHeader);
    const sym_sz: u32 = @sizeOf(symbols.Symbol);
    const str_off: u32 = sym_off + sym_sz * 3;
    const sh_off: u32 = (str_off + @as(u32, strtab.len) + 3) & ~@as(u32, 3);
    const sh_sz: u32 = @sizeOf(symbols.SectionHeader);
    var hdr = std.mem.zeroes(elf.Header);
    hdr.magic = .{ 0x7f, 'E', 'L', 'F' };
    hdr.class = 1;
    hdr.data = 1;
    hdr.version = 1;
    hdr.e_type = 2;
    hdr.e_machine = elf.em_arm;
    hdr.e_version = 1;
    hdr.e_entry = 0x30001;
    hdr.e_phoff = ph_off;
    hdr.e_shoff = sh_off;
    hdr.e_ehsize = @sizeOf(elf.Header);
    hdr.e_phentsize = @sizeOf(elf.ProgramHeader);
    hdr.e_phnum = 1;
    hdr.e_shentsize = sh_sz;
    hdr.e_shnum = 3;
    putBytes(buf, 0, &hdr);
    const ph: elf.ProgramHeader = .{
        .p_type = elf.pt_load,
        .p_offset = 0,
        .p_vaddr = 0x30000,
        .p_paddr = 0x30000,
        .p_filesz = code_memsz,
        .p_memsz = code_memsz,
        .p_flags = code_flags,
        .p_align = 4,
    };
    putBytes(buf, ph_off, &ph);
    const fn_sym: symbols.Symbol = .{
        .st_name = 1,
        .st_value = 0x30011,
        .st_size = 0x20,
        .st_info = symbols.symbol_type.func,
        .st_other = 0,
        .st_shndx = 1,
    };
    const data_sym: symbols.Symbol = .{
        .st_name = 11,
        .st_value = 0x50000,
        .st_size = 4,
        .st_info = 1,
        .st_other = 0,
        .st_shndx = 1,
    };
    putBytes(buf, sym_off + sym_sz, &fn_sym);
    putBytes(buf, sym_off + sym_sz * 2, &data_sym);
    @memcpy(buf[str_off..][0..strtab.len], strtab);
    var sh_sym = std.mem.zeroes(symbols.SectionHeader);
    sh_sym.sh_type = symbols.section_type.symtab;
    sh_sym.sh_offset = sym_off;
    sh_sym.sh_size = sym_sz * 3;
    sh_sym.sh_link = 2;
    sh_sym.sh_addralign = 4;
    sh_sym.sh_entsize = sym_sz;
    var sh_str = std.mem.zeroes(symbols.SectionHeader);
    sh_str.sh_type = 3;
    sh_str.sh_offset = str_off;
    sh_str.sh_size = strtab.len;
    sh_str.sh_addralign = 1;
    putBytes(buf, sh_off + sh_sz, &sh_sym);
    putBytes(buf, sh_off + sh_sz * 2, &sh_str);
    return elf.Image.init(buf);
}

test "rtos module symbols relocate Thumb functions, filter non-code, and reject overflow" {
    var raw: [512]u8 = undefined;
    try std.testing.expectEqual(@as(?Module, null), Module.at(try buildTestModuleElf(&raw, 4, 0x100), 0x2201_0000));
    try std.testing.expectEqual(@as(?Module, null), Module.at(try buildTestModuleElf(&raw, elf.pf_x, 0), 0x2201_0000));
    const valid = try buildTestModuleElf(&raw, elf.pf_x, 0x100);
    try std.testing.expectEqual(@as(?Module, null), Module.at(valid, 0xFFFF_FF80));
    const mod = Module.at(valid, 0x2201_0000) orelse return error.MissingModule;
    try std.testing.expectEqual(@as(?u32, 0x2201_0011), mod.addressOf("mod_entry"));
    try std.testing.expectEqual(@as(?u32, null), mod.addressOf("mod_data"));
    try std.testing.expectEqual(@as(?u32, null), mod.addressOf("missing"));
    const hit = mod.inside(0x2201_0018) orelse return error.MissingSymbol;
    try std.testing.expectEqualStrings("mod_entry", hit.name);
    try std.testing.expectEqual(@as(?symbols.Inside, null), mod.inside(0x2200_FFFF));
    try std.testing.expectEqual(@as(?symbols.Inside, null), mod.inside(0x2201_0100));
}
