//! Extended debug and rewind wire payloads for `ra8_emulator.wasm`
//! (RA8EMU-1611). Every struct and packed row layout matches
//! `src/interfaces/rpc/session/{disasm,backtrace,locals,branch}_wire.zig`
//! byte-for-byte.
const std = @import("std");

const proto = @import("proto.zig");

const rpc = proto.rpc;

pub const CoreFrame = struct { core: proto.Core, frame: u32 };

// --- Backtrace (0x0120) ---

pub const backtrace_frames: usize = 32;
pub const frame_name_cap: usize = 40;
pub const frame_file_cap: usize = 32;
pub const frame_bytes: usize = 1 + 4 + 1 + 4 + 4 + 4 + frame_name_cap + 4 + frame_file_cap;
pub const backtrace_bytes: usize = backtrace_frames * frame_bytes;

pub const Backtrace = struct {
    core: proto.Core,
    count: u8,
    frames: []const u8,
    pub const max_len = .{ .frames = backtrace_bytes };
};

pub const StackFrame = struct {
    pc: u32,
    interrupted: u8,
    offset: u32,
    line: u32,
    name: []const u8,
    file: []const u8,
    pub const max_len = .{ .name = frame_name_cap, .file = frame_file_cap };
};

pub fn putFrame(out: []u8, at: *usize, frame: StackFrame) !void {
    if (at.* >= out.len) return error.Oversize;
    const body = try rpc.codec.encode(StackFrame, frame, out[at.* + 1 ..]);
    if (body.len > std.math.maxInt(u8)) return error.Oversize;
    out[at.*] = @intCast(body.len);
    at.* += 1 + body.len;
}

// --- Locals (0x0129, 0x012A) ---

pub const locals_rows: usize = 32;
pub const local_name_cap: usize = 40;
pub const local_type_cap: usize = 40;
pub const local_row_bytes: usize = 1 + local_name_cap + 4 + local_type_cap + 4 + 4 + 1 + 8 + 8;
pub const locals_bytes: usize = locals_rows * local_row_bytes;

pub const where_kinds = struct {
    pub const none: u8 = 0;
    pub const frame: u8 = 1;
    pub const register: u8 = 2;
    pub const in_register: u8 = 3;
    pub const address: u8 = 4;
};

pub const Locals = struct {
    core: proto.Core,
    count: u8,
    rows: []const u8,
    pub const max_len = .{ .rows = locals_bytes };
};

pub const LocalRow = struct {
    name: []const u8,
    type_name: []const u8,
    size: u32,
    where_kind: u8,
    where_a: u64,
    where_b: u64,
    pub const max_len = .{ .name = local_name_cap, .type_name = local_type_cap };
};

pub fn putLocal(out: []u8, at: *usize, row: LocalRow) !void {
    if (at.* >= out.len) return error.Oversize;
    const body = try rpc.codec.encode(LocalRow, row, out[at.* + 1 ..]);
    if (body.len > std.math.maxInt(u8)) return error.Oversize;
    out[at.*] = @intCast(body.len);
    at.* += 1 + body.len;
}

// --- Disassembly (0x012F, 0x01A0) ---

pub const disasm_max_rows: usize = 64;
pub const disasm_text_cap: usize = 96;
pub const disasm_sym_cap: usize = 48;
pub const disasm_pseudo_cap: usize = 128;
pub const disasm_row_bytes: usize =
    4 + 1 + 1 + 4 + 1 + disasm_text_cap + 1 + disasm_sym_cap + 1 + disasm_pseudo_cap;
pub const disasm_bytes: usize = disasm_max_rows * disasm_row_bytes;

pub const DisasmAsk = struct {
    core: proto.Core,
    address: u32 = 0,
    count: u8 = 24,
    use_pc: u8 = 0,
};

pub const DisasmReply = struct {
    core: proto.Core,
    pc: u32,
    count: u8,
    rows: []const u8,
    pub const max_len = .{ .rows = disasm_bytes };
};

pub const DisasmRow = struct {
    address: u32,
    size: u8,
    decoded: u8,
    raw: [4]u8 = .{ 0, 0, 0, 0 },
    text: []const u8 = "",
    symbol: []const u8 = "",
    pseudo: []const u8 = "",
};

pub fn putDisasm(out: []u8, at: *usize, row: DisasmRow) error{Oversize}!void {
    const tlen = @min(row.text.len, disasm_text_cap);
    const slen = @min(row.symbol.len, disasm_sym_cap);
    const plen = @min(row.pseudo.len, disasm_pseudo_cap);
    const needed = 4 + 1 + 1 + 4 + 1 + tlen + 1 + slen + 1 + plen;
    if (at.* > out.len or needed > out.len - at.*) return error.Oversize;
    std.mem.writeInt(u32, out[at.*..][0..4], row.address, .little);
    out[at.* + 4] = row.size;
    out[at.* + 5] = row.decoded;
    @memcpy(out[at.* + 6 ..][0..4], &row.raw);
    out[at.* + 10] = @intCast(tlen);
    @memcpy(out[at.* + 11 ..][0..tlen], row.text[0..tlen]);
    const sym_at = at.* + 11 + tlen;
    out[sym_at] = @intCast(slen);
    @memcpy(out[sym_at + 1 ..][0..slen], row.symbol[0..slen]);
    const pseudo_at = sym_at + 1 + slen;
    out[pseudo_at] = @intCast(plen);
    @memcpy(out[pseudo_at + 1 ..][0..plen], row.pseudo[0..plen]);
    at.* = pseudo_at + 1 + plen;
}

pub const Disassemble = struct { core: proto.Core, address: u32, count: u16 };

pub const Disassembly = struct {
    core: proto.Core,
    count: u16,
    next: u32,
    text: []const u8,
    pub const max_len = .{ .text = 32_768 };
};

// --- Rewind & Branching (0x012C, 0x012D, 0x0130..0x0135, 0x01A2) ---

pub const Seek = struct {
    target: []const u8,
    pub const max_len = .{ .target = 256 };
};

pub const TransportEvent = struct {
    epoch: u64,
    phase: u8,
    target_ns: u64,
    reached_ns: u64,
    slices: u64,
    finished: u8,
    core: proto.Core,
    from_ns: u64,
    to_ns: u64,
    reason: proto.StopReason,
    address: u32,
};

pub const branch_item_bytes: usize = 30;
pub const branch_list_bytes: usize = 65_536;
pub const branch_max_items: usize = branch_list_bytes / branch_item_bytes;

pub const BranchItem = struct {
    id: u32,
    parent: u32,
    fork_r: u64,
    recorded_end_r: u64,
    child_count: u32,
    reason: u8,
    flags: u8,
};

pub fn putBranch(bytes: []u8, index: usize, item: BranchItem) void {
    const at = bytes[index * branch_item_bytes ..][0..branch_item_bytes];
    std.mem.writeInt(u32, at[0..4], item.id, .little);
    std.mem.writeInt(u32, at[4..8], item.parent, .little);
    std.mem.writeInt(u64, at[8..16], item.fork_r, .little);
    std.mem.writeInt(u64, at[16..24], item.recorded_end_r, .little);
    std.mem.writeInt(u32, at[24..28], item.child_count, .little);
    at[28] = item.reason;
    at[29] = item.flags;
}

pub const BranchList = struct {
    count: u32,
    bytes: []const u8,
    pub const max_len = .{ .bytes = branch_list_bytes };
};

pub const BranchSwitch = struct { branch: u32 };
pub const BranchDelete = struct { branch: u32, confirm: u8 = 0 };
pub const BranchConfirmFork = struct { confirm: u8 = 1 };
pub const BranchCancelFork = struct {};
pub const ForkStatus = struct { pending: u8, reason: u8, branch: u32, r: u64 };

test "proto_ext packed writers encode StackFrame, LocalRow, DisasmRow, and BranchItem cleanly" {
    var buf: [512]u8 = undefined;
    var at: usize = 0;
    try putFrame(&buf, &at, .{ .pc = 0x2000, .interrupted = 0, .offset = 4, .line = 10, .name = "main", .file = "a.c" });
    try std.testing.expect(at > 1);
    at = 0;
    try putLocal(&buf, &at, .{
        .name = "x",
        .type_name = "u32",
        .size = 4,
        .where_kind = where_kinds.frame,
        .where_a = 8,
        .where_b = 0,
    });
    try std.testing.expect(at > 1);
    at = 0;
    try putDisasm(&buf, &at, .{ .address = 0x100, .size = 2, .decoded = 1, .text = "nop" });
    try std.testing.expectEqual(@as(usize, 16), at);
    putBranch(&buf, 0, .{ .id = 1, .parent = 0, .fork_r = 10, .recorded_end_r = 20, .child_count = 0, .reason = 1, .flags = 1 });
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf[0..4], .little));
}
