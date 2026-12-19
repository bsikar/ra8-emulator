//! `.ra8trace` crash reproducer binary codec (RA8EMU-1441).
//!
//! Serializes and deserializes self-contained crash reproducers in memory
//! (ADR 0004 D20: returns owned bytes; CLI/host writes them to disk). Each
//! trace carries the target ELF digest, crash signature, fault registers,
//! injection target, minimized input payload, recent PC trace ring, optional
//! metadata text, and a trailing CRC-32 checksum.
const std = @import("std");

const oracle = @import("oracle.zig");

pub const magic = "RA8TRACE".*;
pub const format_version: u16 = 1;
pub const header_bytes: usize = 8 + 2 + 2 + 4 + 32 + 8 + 2 + 2 + (9 * 4) + 8 + 8 + (3 * 4);
pub const max_input_bytes: usize = 1024 * 1024;
pub const max_pc_trace: usize = 4096;
pub const max_meta_bytes: usize = 64 * 1024;

pub const Error = error{
    Truncated,
    BadMagic,
    UnsupportedVersion,
    BadChecksum,
    LimitExceeded,
    OutOfMemory,
};

pub const Reproducer = struct {
    part_id: u32 = 0,
    elf_digest: [32]u8 = @splat(0),
    signature: u64 = 0,
    crash_kind: oracle.CrashKind = .hard_fault,
    inject_kind: u16 = 1,
    inject_addr: u32 = 0,
    trigger_pc: u32 = 0,
    stop_pc: u32 = 0,
    crash_pc: u32 = 0,
    crash_lr: u32 = 0,
    crash_sp: u32 = 0,
    cfsr: u32 = 0,
    hfsr: u32 = 0,
    fault_addr: u32 = 0,
    instructions_run: u64 = 0,
    seed: u64 = 0,
    input: []const u8 = &.{},
    pc_trace: []const u32 = &.{},
    metadata: []const u8 = &.{},
};

pub const Decoded = struct {
    allocator: std.mem.Allocator,
    repro: Reproducer,
    input_buf: []u8,
    pc_buf: []u32,
    meta_buf: []u8,

    pub fn deinit(self: *Decoded) void {
        if (self.input_buf.len > 0) self.allocator.free(self.input_buf);
        if (self.pc_buf.len > 0) self.allocator.free(self.pc_buf);
        if (self.meta_buf.len > 0) self.allocator.free(self.meta_buf);
        self.* = undefined;
    }
};

pub const CrashMeta = struct {
    part_id: u32,
    elf_digest: [32]u8,
    signature: u64,
    inject_kind: u16,
    inject_addr: u32,
    trigger_pc: u32,
    stop_pc: u32,
    seed: u64,
};

pub fn encodeCrash(
    allocator: std.mem.Allocator,
    meta: CrashMeta,
    info: oracle.CrashInfo,
    input: []const u8,
    pcs: []const u32,
) Error![]u8 {
    return encode(allocator, .{
        .part_id = meta.part_id,
        .elf_digest = meta.elf_digest,
        .signature = meta.signature,
        .crash_kind = info.kind,
        .inject_kind = meta.inject_kind,
        .inject_addr = meta.inject_addr,
        .trigger_pc = meta.trigger_pc,
        .stop_pc = meta.stop_pc,
        .crash_pc = info.pc,
        .crash_lr = info.lr,
        .crash_sp = info.sp,
        .cfsr = info.cfsr,
        .hfsr = info.hfsr,
        .fault_addr = info.fault_addr,
        .instructions_run = info.instructions_run,
        .seed = meta.seed,
        .input = input,
        .pc_trace = pcs,
        .metadata = info.kind.name(),
    });
}

/// Compute a 32-byte SHA-256 digest of a firmware ELF image for trace binding.
pub fn digestElf(elf_bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(elf_bytes, &out, .{});
    return out;
}

/// Encode `repro` into an owned `.ra8trace` byte buffer with trailing CRC-32.
pub fn encode(allocator: std.mem.Allocator, repro: Reproducer) Error![]u8 {
    if (repro.input.len > max_input_bytes or
        repro.pc_trace.len > max_pc_trace or
        repro.metadata.len > max_meta_bytes)
    {
        return Error.LimitExceeded;
    }

    const total = header_bytes + repro.input.len + (repro.pc_trace.len * 4) + repro.metadata.len + 4;
    const out = try allocator.alloc(u8, total);
    errdefer allocator.free(out);

    var at: usize = 0;
    writeSlice(out, &at, &magic);
    writeInt(u16, out, &at, format_version);
    writeInt(u16, out, &at, 0);
    writeInt(u32, out, &at, repro.part_id);
    writeSlice(out, &at, &repro.elf_digest);
    writeInt(u64, out, &at, repro.signature);
    writeInt(u16, out, &at, @backingInt(repro.crash_kind));
    writeInt(u16, out, &at, repro.inject_kind);
    writeInt(u32, out, &at, repro.inject_addr);
    writeInt(u32, out, &at, repro.trigger_pc);
    writeInt(u32, out, &at, repro.stop_pc);
    writeInt(u32, out, &at, repro.crash_pc);
    writeInt(u32, out, &at, repro.crash_lr);
    writeInt(u32, out, &at, repro.crash_sp);
    writeInt(u32, out, &at, repro.cfsr);
    writeInt(u32, out, &at, repro.hfsr);
    writeInt(u32, out, &at, repro.fault_addr);
    writeInt(u64, out, &at, repro.instructions_run);
    writeInt(u64, out, &at, repro.seed);
    writeInt(u32, out, &at, @intCast(repro.input.len));
    writeInt(u32, out, &at, @intCast(repro.pc_trace.len));
    writeInt(u32, out, &at, @intCast(repro.metadata.len));

    writeSlice(out, &at, repro.input);
    for (repro.pc_trace) |pc| {
        writeInt(u32, out, &at, pc);
    }
    writeSlice(out, &at, repro.metadata);

    const crc = std.hash.Crc32.hash(out[0..at]);
    writeInt(u32, out, &at, crc);
    return out;
}

/// Decode and validate a `.ra8trace` byte slice.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (bytes.len < header_bytes + 4) return Error.Truncated;
    if (!std.mem.eql(u8, bytes[0..8], &magic)) return Error.BadMagic;

    const payload_end = bytes.len - 4;
    const expected_crc = std.mem.readInt(u32, bytes[payload_end..][0..4], .little);
    if (std.hash.Crc32.hash(bytes[0..payload_end]) != expected_crc) return Error.BadChecksum;

    var at: usize = 8;
    const version = readInt(u16, bytes, &at);
    if (version != format_version) return Error.UnsupportedVersion;
    _ = readInt(u16, bytes, &at); // flags

    var repro: Reproducer = .{};
    repro.part_id = readInt(u32, bytes, &at);
    @memcpy(&repro.elf_digest, bytes[at..][0..32]);
    at += 32;
    repro.signature = readInt(u64, bytes, &at);
    const kind_raw = readInt(u16, bytes, &at);
    repro.crash_kind = std.enums.fromInt(oracle.CrashKind, kind_raw) orelse return Error.UnsupportedVersion;
    repro.inject_kind = readInt(u16, bytes, &at);
    repro.inject_addr = readInt(u32, bytes, &at);
    repro.trigger_pc = readInt(u32, bytes, &at);
    repro.stop_pc = readInt(u32, bytes, &at);
    repro.crash_pc = readInt(u32, bytes, &at);
    repro.crash_lr = readInt(u32, bytes, &at);
    repro.crash_sp = readInt(u32, bytes, &at);
    repro.cfsr = readInt(u32, bytes, &at);
    repro.hfsr = readInt(u32, bytes, &at);
    repro.fault_addr = readInt(u32, bytes, &at);
    repro.instructions_run = readInt(u64, bytes, &at);
    repro.seed = readInt(u64, bytes, &at);

    const input_len: usize = readInt(u32, bytes, &at);
    const pc_len: usize = readInt(u32, bytes, &at);
    const meta_len: usize = readInt(u32, bytes, &at);
    if (input_len > max_input_bytes or pc_len > max_pc_trace or meta_len > max_meta_bytes) {
        return Error.LimitExceeded;
    }
    const need = input_len + (pc_len * 4) + meta_len;
    if (at + need != payload_end) return Error.Truncated;

    const input_buf: []u8 = if (input_len > 0) try allocator.dupe(u8, bytes[at..][0..input_len]) else &.{};
    errdefer if (input_buf.len > 0) allocator.free(input_buf);
    at += input_len;

    const pc_buf: []u32 = if (pc_len > 0) try allocator.alloc(u32, pc_len) else &.{};
    errdefer if (pc_buf.len > 0) allocator.free(pc_buf);
    for (pc_buf) |*slot| {
        slot.* = readInt(u32, bytes, &at);
    }

    const meta_buf: []u8 = if (meta_len > 0) try allocator.dupe(u8, bytes[at..][0..meta_len]) else &.{};
    errdefer if (meta_buf.len > 0) allocator.free(meta_buf);

    repro.input = input_buf;
    repro.pc_trace = pc_buf;
    repro.metadata = meta_buf;
    return .{
        .allocator = allocator,
        .repro = repro,
        .input_buf = input_buf,
        .pc_buf = pc_buf,
        .meta_buf = meta_buf,
    };
}

fn writeSlice(out: []u8, at: *usize, src: []const u8) void {
    if (src.len == 0) return;
    @memcpy(out[at.*..][0..src.len], src);
    at.* += src.len;
}

fn writeInt(comptime T: type, out: []u8, at: *usize, value: T) void {
    const size = @sizeOf(T);
    std.mem.writeInt(T, out[at.*..][0..size], value, .little);
    at.* += size;
}

fn readInt(comptime T: type, bytes: []const u8, at: *usize) T {
    const size = @sizeOf(T);
    const val = std.mem.readInt(T, bytes[at.*..][0..size], .little);
    at.* += size;
    return val;
}

// --- tests ---

test "trace encode and decode round-trips and catches corruption" {
    const allocator = std.testing.allocator;
    const pcs = [_]u32{ 0x0200_0100, 0x0200_0104, 0x0200_0110 };
    const orig: Reproducer = .{
        .part_id = 1,
        .elf_digest = digestElf("fake-elf-bytes"),
        .signature = 0x1122_3344_5566_7788,
        .crash_kind = .mpu_violation,
        .inject_kind = 1,
        .inject_addr = 0x2200_0000,
        .trigger_pc = 0x0200_0040,
        .stop_pc = 0x0200_0080,
        .crash_pc = 0x0200_0110,
        .crash_lr = 0x0200_0055,
        .crash_sp = 0x2200_3F00,
        .cfsr = 0x82,
        .hfsr = 0x4000_0000,
        .fault_addr = 0x4000_1000,
        .instructions_run = 42,
        .seed = 999,
        .input = "RA8!\xDE\xAD",
        .pc_trace = &pcs,
        .metadata = "{\"kind\":\"MpuViolation\"}",
    };

    const bytes = try encode(allocator, orig);
    defer allocator.free(bytes);

    var dec = try decode(allocator, bytes);
    defer dec.deinit();
    try std.testing.expectEqual(orig.signature, dec.repro.signature);
    try std.testing.expectEqual(orig.crash_kind, dec.repro.crash_kind);
    try std.testing.expectEqual(orig.crash_pc, dec.repro.crash_pc);
    try std.testing.expectEqualSlices(u8, orig.input, dec.repro.input);
    try std.testing.expectEqualSlices(u32, orig.pc_trace, dec.repro.pc_trace);
    try std.testing.expectEqualStrings(orig.metadata, dec.repro.metadata);

    // Flip one byte and verify CRC rejects it.
    bytes[header_bytes] ^= 0xFF;
    try std.testing.expectError(Error.BadChecksum, decode(allocator, bytes));
    try std.testing.expectError(Error.Truncated, decode(allocator, bytes[0..12]));
}
