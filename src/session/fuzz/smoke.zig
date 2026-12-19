//! Built-in bare-metal Cortex-M85 Thumb-2 smoke target for CI fuzz regression
//! validation (RA8EMU-1443).
//!
//! Constructs a valid in-memory ELF32 binary placed at RA8D2 MRAM
//! (`0x0200_0000`) with a vector table and a multi-branch parser checking a
//! 4-byte magic sequence (`"RA8!"`) byte by byte before triggering a genuine
//! architectural UsageFault/HardFault (`udf #0`). Lets `--smoke` verify the
//! entire snapshot-reset coverage-guided fuzzing pipeline with zero external
//! fixtures.
const std = @import("std");

const elf = @import("ra8_board").image.elf;

pub const load_base: u32 = 0x0200_0000;
pub const target_buf_addr: u32 = 0x2200_0000;
pub const initial_sp: u32 = 0x2200_4000;
pub const trigger_pc: u32 = load_base + 0x40;
pub const stop_pc: u32 = load_base + 0x6A;
pub const hardfault_pc: u32 = load_base + 0x70;

const seg_size: usize = 0x80;
const seg_offset: usize = @sizeOf(elf.Header) + @sizeOf(elf.ProgramHeader);

// Multi-branch parser at 0x40 (expects r0 = buf, r1 = len):
// Checks len >= 4 and bytes 'R','A','8','!', dirties SRAM, then executes `udf #0`.
const parser_code = [_]u16{
    0x2904, 0xD312, // cmp r1, #4; blo 0x6A
    0x7802, 0x2A52, 0xD10F, // ldrb r2, [r0,#0]; cmp r2, #'R'; bne 0x6A
    0x7842, 0x2A41, 0xD10C, // ldrb r2, [r0,#1]; cmp r2, #'A'; bne 0x6A
    0x7882, 0x2A38, 0xD109, // ldrb r2, [r0,#2]; cmp r2, #'8'; bne 0x6A
    0x78C2, 0x2A21, 0xD106, // ldrb r2, [r0,#3]; cmp r2, #'!'; bne 0x6A
    0x6102, 0xDE00, // str r2, [r0,#16]; udf #0
    0xBF00, 0xBF00, 0xBF00, 0xBF00, 0xBF00, // nops
    0xBF00, 0xE7FD, // stop_pc (0x6A): nop; b 0x6A
    0xBF00, // pad
    0xE7FE, // hardfault_pc (0x70): b .
};

/// Build a valid in-memory ARM Cortex-M85 ELF32 image for smoke fuzzing.
/// Caller frees the returned slice.
pub fn buildElf(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const out = try allocator.alloc(u8, seg_offset + seg_size);
    @memset(out, 0);
    writeHeaders(out);

    const seg = out[seg_offset..][0..seg_size];
    putWord(seg, 0x00, initial_sp);
    putWord(seg, 0x04, trigger_pc | 1);
    putWord(seg, 0x0C, hardfault_pc | 1);
    for (parser_code, 0..) |hw, i| {
        std.mem.writeInt(u16, seg[0x40 + i * 2 ..][0..2], hw, .little);
    }
    return out;
}

fn writeHeaders(out: []u8) void {
    const head: elf.Header = .{
        .magic = "\x7fELF".*,
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = trigger_pc | 1,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 0,
        .e_flags = 0x0500_0200,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    @memcpy(out[0..@sizeOf(elf.Header)], std.mem.asBytes(&head));

    const phdr: elf.ProgramHeader = .{
        .p_type = elf.pt_load,
        .p_offset = seg_offset,
        .p_vaddr = load_base,
        .p_paddr = load_base,
        .p_filesz = seg_size,
        .p_memsz = seg_size,
        .p_flags = elf.pf_x | 4,
        .p_align = 4,
    };
    @memcpy(out[@sizeOf(elf.Header)..seg_offset], std.mem.asBytes(&phdr));
}

fn putWord(buf: []u8, offset: usize, val: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], val, .little);
}

// --- tests ---

test "buildElf emits a valid ARM ELF32 loadable by elf.Image" {
    const allocator = std.testing.allocator;
    const bytes = try buildElf(allocator);
    defer allocator.free(bytes);

    const img = try elf.Image.init(bytes);
    try std.testing.expect(img.bytes.len >= seg_offset + seg_size);
    try std.testing.expectEqual(initial_sp, std.mem.readInt(u32, bytes[84..88], .little));
}
