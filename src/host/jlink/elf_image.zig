//! Admission checks for 32-bit little-endian Arm (`EM_ARM`) firmware ELFs
//! before programming physical flash: header verification, bounded `PT_LOAD`
//! extraction, target flash-window containment (blocking wrong-part images and
//! option-byte regions), and SHA-256 hex fingerprinting.
const std = @import("std");

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_segments: usize = 16;

const et_exec: u16 = 2;
const em_arm: u16 = 40;
const pt_load: u32 = 1;

pub const Segment = struct {
    paddr: u32,
    bytes: []const u8,
};

pub const Summary = struct {
    entry: u32,
    total_bytes: usize,
    segments: []const Segment,
};

const Header = struct {
    entry: u32,
    phoff: usize,
    phentsize: usize,
    phnum: usize,
};

pub fn parse(elf: []const u8, out: *[max_segments]Segment) !Summary {
    const hdr = try parseHeader(elf);
    var count: usize = 0;
    var total_bytes: usize = 0;
    for (0..hdr.phnum) |index| {
        const maybe = try parseProgramHeader(elf, hdr.phoff + index * hdr.phentsize);
        const seg = maybe orelse continue;
        if (count == max_segments) return error.TooManySegments;
        out[count] = seg;
        count += 1;
        total_bytes += seg.bytes.len;
    }
    if (count == 0 or total_bytes == 0) return error.EmptyLoadImage;
    return .{ .entry = hdr.entry, .total_bytes = total_bytes, .segments = out[0..count] };
}

fn parseHeader(elf: []const u8) !Header {
    if (elf.len < 52 or elf.len > max_elf_bytes) return error.InvalidElf;
    if (!std.mem.eql(u8, elf[0..4], "\x7fELF")) return error.NotElf;
    if (elf[4] != 1 or elf[5] != 1 or elf[6] != 1) return error.UnsupportedElfTarget;
    if (readU16(elf, 16) != et_exec or readU16(elf, 18) != em_arm) return error.UnsupportedElfTarget;
    const phoff: usize = readU32(elf, 28);
    const phentsize: usize = readU16(elf, 42);
    const phnum: usize = readU16(elf, 44);
    if (phentsize < 32 or phnum == 0 or phnum > 64) return error.InvalidElf;
    const table_bytes = std.math.mul(usize, phentsize, phnum) catch return error.InvalidElf;
    const table_end = std.math.add(usize, phoff, table_bytes) catch return error.InvalidElf;
    if (table_end > elf.len) return error.InvalidElf;
    return .{ .entry = readU32(elf, 24), .phoff = phoff, .phentsize = phentsize, .phnum = phnum };
}

fn parseProgramHeader(elf: []const u8, base: usize) !?Segment {
    if (readU32(elf, base) != pt_load) return null;
    const filesz: usize = readU32(elf, base + 16);
    const memsz: usize = readU32(elf, base + 20);
    if (filesz > memsz) return error.InvalidElf;
    if (filesz == 0) return null;
    const offset: usize = readU32(elf, base + 4);
    const seg_end = std.math.add(usize, offset, filesz) catch return error.InvalidElf;
    if (seg_end > elf.len) return error.InvalidElf;
    const paddr = readU32(elf, base + 12);
    const memsz_u32 = std.math.cast(u32, memsz) orelse return error.AddressOutOfRange;
    _ = std.math.add(u32, paddr, memsz_u32) catch return error.AddressOutOfRange;
    return .{ .paddr = paddr, .bytes = elf[offset..seg_end] };
}

pub fn checkWindow(segments: []const Segment, flash_base: u32, flash_size: u32) !void {
    if (flash_size == 0) return error.InvalidFlashWindow;
    const window_end = std.math.add(u32, flash_base, flash_size) catch return error.InvalidFlashWindow;
    for (segments) |seg| {
        const seg_len = std.math.cast(u32, seg.bytes.len) orelse return error.AddressOutOfRange;
        if (seg_len == 0) {
            if (seg.paddr < flash_base or seg.paddr >= window_end) return error.AddressOutOfRange;
            continue;
        }
        const seg_end = std.math.add(u32, seg.paddr, seg_len) catch return error.AddressOutOfRange;
        if (seg.paddr < flash_base or seg_end > window_end) return error.AddressOutOfRange;
    }
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn readU16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

fn readU32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

const elf_image = @This();

fn makeSyntheticArmElf(paddr: u32, payload: []const u8, out: []u8) []const u8 {
    @memset(out[0..84], 0);
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1; // ELFCLASS32
    out[5] = 1; // ELFDATA2LSB
    out[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, out[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, out[18..20], 40, .little); // EM_ARM
    std.mem.writeInt(u32, out[20..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], paddr | 1, .little);
    std.mem.writeInt(u32, out[28..32], 52, .little); // e_phoff
    std.mem.writeInt(u16, out[40..42], 52, .little);
    std.mem.writeInt(u16, out[42..44], 32, .little); // e_phentsize
    std.mem.writeInt(u16, out[44..46], 1, .little); // e_phnum

    // Single PT_LOAD header at offset 52..84, payload at 84..
    std.mem.writeInt(u32, out[52..56], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, out[56..60], 84, .little); // p_offset
    std.mem.writeInt(u32, out[60..64], paddr, .little); // p_vaddr
    std.mem.writeInt(u32, out[64..68], paddr, .little); // p_paddr
    std.mem.writeInt(u32, out[68..72], @intCast(payload.len), .little); // p_filesz
    std.mem.writeInt(u32, out[72..76], @intCast(payload.len), .little); // p_memsz
    @memcpy(out[84..][0..payload.len], payload);
    return out[0 .. 84 + payload.len];
}

test "elf_image admits ARM32 flash images and rejects wrong-part or option-byte windows" {
    var raw_ra8: [256]u8 = undefined;
    const ra8_elf = makeSyntheticArmElf(0x0200_0000, "ra8e1-code", &raw_ra8);
    var segs: [elf_image.max_segments]elf_image.Segment = undefined;
    const summary = try elf_image.parse(ra8_elf, &segs);
    try std.testing.expectEqual(@as(usize, 1), summary.segments.len);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), summary.segments[0].paddr);
    try std.testing.expectEqual(@as(usize, 10), summary.total_bytes);

    // Fits RA8E1 code flash (0x0200_0000..0x0210_0000), rejected by RA4T1 (0x0000_0000..0x0004_0000).
    try elf_image.checkWindow(summary.segments, 0x0200_0000, 0x0010_0000);
    try std.testing.expectError(
        error.AddressOutOfRange,
        elf_image.checkWindow(
            summary.segments,
            0x0000_0000,
            0x0004_0000,
        ),
    );

    // Option-setting flash (0x0300_A100 on RA8E1) is rejected before touching hardware.
    var raw_opt: [256]u8 = undefined;
    const opt_elf = makeSyntheticArmElf(0x0300_A100, "ofs", &raw_opt);
    const opt_sum = try elf_image.parse(opt_elf, &segs);
    try std.testing.expectError(
        error.AddressOutOfRange,
        elf_image.checkWindow(
            opt_sum.segments,
            0x0200_0000,
            0x0010_0000,
        ),
    );

    // Non-ELF and non-ARM ELF headers fail closed.
    try std.testing.expectError(
        error.NotElf,
        elf_image.parse(
            "not-an-elf-binary----------------------------------------",
            &segs,
        ),
    );
    raw_ra8[18] = 62; // EM_X86_64
    try std.testing.expectError(error.UnsupportedElfTarget, elf_image.parse(ra8_elf, &segs));
}

test "elf_image guards paddr+memsz overflow and checkWindow zero-len/overflow boundaries" {
    var raw: [256]u8 = undefined;
    const elf = makeSyntheticArmElf(0xFFFF_FFF0, "abcd", &raw);
    // Patch p_memsz to 0x20 so paddr + memsz wraps u32 even though paddr + filesz fits.
    std.mem.writeInt(u32, raw[72..76], 0x20, .little);
    var segs: [elf_image.max_segments]elf_image.Segment = undefined;
    try std.testing.expectError(error.AddressOutOfRange, elf_image.parse(elf, &segs));

    const empty_at_end = [_]elf_image.Segment{.{ .paddr = 0x0210_0000, .bytes = "" }};
    try std.testing.expectError(error.AddressOutOfRange, elf_image.checkWindow(&empty_at_end, 0x0200_0000, 0x0010_0000));
    const empty_inside = [_]elf_image.Segment{.{ .paddr = 0x0200_0000, .bytes = "" }};
    try elf_image.checkWindow(&empty_inside, 0x0200_0000, 0x0010_0000);
    const wrap_seg = [_]elf_image.Segment{.{ .paddr = 0xFFFF_FFFE, .bytes = "abcd" }};
    try std.testing.expectError(error.AddressOutOfRange, elf_image.checkWindow(&wrap_seg, 0xFFFF_FF00, 0xFF));
    try std.testing.expectError(error.InvalidFlashWindow, elf_image.checkWindow(&empty_inside, 0x0200_0000, 0));
    try std.testing.expectError(error.InvalidFlashWindow, elf_image.checkWindow(&empty_inside, 0xFFFF_FFF0, 0x20));
}
