//! DWARF variable location classification and frame-base evaluation.
const Cursor = @import("cursor.zig").Cursor;
const frame = @import("frame.zig");
const std = @import("std");
const unwind = @import("../unwind/unwind.zig");

const dwarf = std.dwarf;

pub const ReadOnlyReason = enum {
    optimized_out,
    const_value,
    location_list,
    composite,
    implicit_value,
    multi_op,
    unsupported_op,
    missing_frame_base,
};

pub const Location = union(enum) {
    frame: i64,
    register_offset: struct { reg: u8, offset: i64 },
    in_register: u8,
    address: u32,
    read_only: ReadOnlyReason,
};

/// Human-readable reason why a variable cannot be written safely.
pub fn reasonText(reason: ReadOnlyReason) []const u8 {
    return switch (reason) {
        .optimized_out => "variable is optimized out (no DWARF location)",
        .const_value => "variable is a compile-time constant (DW_AT_const_value)",
        .location_list => "variable uses a DWARF location list (read-only here)",
        .composite => "variable has a composite DWARF location (DW_OP_piece)",
        .implicit_value => "variable has an implicit DWARF value (no mutable storage)",
        .multi_op => "variable uses a multi-op DWARF location expression (read-only)",
        .unsupported_op => "variable uses an unsupported DWARF location opcode",
        .missing_frame_base => "frame base unavailable to resolve local stack offset",
    };
}

/// Compute the byte address of `frame_base_expr` at the registers in `regs`.
pub fn frameBaseAddress(frame_bytes: []const u8, expr: []const u8, regs: unwind.Registers) error{MissingFrameBase}!u32 {
    if (expr.len == 0) return error.MissingFrameBase;
    var cur = Cursor{ .bytes = expr };
    const op = cur.byte() catch return error.MissingFrameBase;
    if (op == dwarf.OP.call_frame_cfa and cur.done()) return cfaFrameBase(frame_bytes, regs);
    if (op >= dwarf.OP.reg0 and op <= dwarf.OP.reg0 + 15 and cur.done()) return regs[op - dwarf.OP.reg0];
    if (op >= dwarf.OP.breg0 and op <= dwarf.OP.breg0 + 15) return bregFrameBase(&cur, regs, op - dwarf.OP.breg0);
    if (op == dwarf.OP.addr and expr.len == 5) {
        const addr = cur.int(u32) catch return error.MissingFrameBase;
        if (cur.done()) return addr;
    }
    return error.MissingFrameBase;
}

fn bregFrameBase(cur: *Cursor, regs: unwind.Registers, reg: usize) error{MissingFrameBase}!u32 {
    const off = cur.sleb() catch return error.MissingFrameBase;
    if (!cur.done()) return error.MissingFrameBase;
    return addSigned(regs[reg], off);
}

fn cfaFrameBase(frame_bytes: []const u8, regs: unwind.Registers) error{MissingFrameBase}!u32 {
    const pc = regs[15] & ~@as(u32, 1);
    const fde = (frame.find(frame_bytes, pc) catch return error.MissingFrameBase) orelse return error.MissingFrameBase;
    const row = frame.rowAt(fde, pc) catch return error.MissingFrameBase;
    if (row.cfa.register >= regs.len) return error.MissingFrameBase;
    return addSigned(regs[row.cfa.register], row.cfa.offset);
}

/// Classify a variable's DWARF `DW_AT_location` into a mutable storage target or read-only reason.
pub fn classify(loc_form: ?u64, loc_bytes: ?[]const u8, has_const_val: bool, addr_size: u8) Location {
    const form = loc_form orelse return .{ .read_only = if (has_const_val) .const_value else .optimized_out };
    if (form == dwarf.FORM.sec_offset or form == dwarf.FORM.loclistx) return .{ .read_only = .location_list };
    const expr = loc_bytes orelse return .{ .read_only = .optimized_out };
    if (expr.len == 0) return .{ .read_only = .optimized_out };
    if (parseSingleOp(expr, addr_size)) |loc| return loc;
    return .{ .read_only = classifyComplexExpr(expr, addr_size) };
}

fn parseSingleOp(expr: []const u8, addr_size: u8) ?Location {
    var cur = Cursor{ .bytes = expr };
    const op = cur.byte() catch return null;
    if (op >= dwarf.OP.reg0 and op <= dwarf.OP.reg31) {
        return if (cur.done()) .{ .in_register = op - dwarf.OP.reg0 } else null;
    }
    if (op >= dwarf.OP.breg0 and op <= dwarf.OP.breg31) {
        const off = cur.sleb() catch return null;
        return if (cur.done()) .{ .register_offset = .{ .reg = op - dwarf.OP.breg0, .offset = off } } else null;
    }
    return parseNamedOp(&cur, op, addr_size);
}

fn parseNamedOp(cur: *Cursor, op: u8, addr_size: u8) ?Location {
    return switch (op) {
        dwarf.OP.fbreg => blk: {
            const off = cur.sleb() catch return null;
            break :blk if (cur.done()) .{ .frame = off } else null;
        },
        dwarf.OP.regx => blk: {
            const reg = cur.uleb() catch return null;
            break :blk if (cur.done() and reg <= 31) .{ .in_register = @intCast(reg) } else null;
        },
        dwarf.OP.bregx => parseBregx(cur),
        dwarf.OP.addr => parseAddrOp(cur, addr_size),
        else => null,
    };
}

fn parseBregx(cur: *Cursor) ?Location {
    const reg = cur.uleb() catch return null;
    const off = cur.sleb() catch return null;
    if (!cur.done() or reg > 31) return null;
    return .{ .register_offset = .{ .reg = @intCast(reg), .offset = off } };
}

fn parseAddrOp(cur: *Cursor, addr_size: u8) ?Location {
    if (addr_size != 4) return null;
    const addr = cur.int(u32) catch return null;
    return if (cur.done()) .{ .address = addr } else null;
}

fn classifyComplexExpr(expr: []const u8, addr_size: u8) ReadOnlyReason {
    var cur = Cursor{ .bytes = expr };
    var ops: usize = 0;
    while (!cur.done()) {
        const op = cur.byte() catch return .unsupported_op;
        ops += 1;
        if (op == dwarf.OP.piece or op == dwarf.OP.bit_piece) return .composite;
        if (op == dwarf.OP.stack_value or
            op == dwarf.OP.implicit_value or
            op == dwarf.OP.implicit_pointer or
            op == dwarf.OP.GNU_implicit_pointer)
        {
            return .implicit_value;
        }
        skipOperands(&cur, op, addr_size) catch return .unsupported_op;
    }
    return if (ops > 1) .multi_op else .unsupported_op;
}

fn skipOperands(cur: *Cursor, op: u8, addr_size: u8) !void {
    switch (op) {
        dwarf.OP.addr => try cur.skip(addr_size),
        dwarf.OP.const1u,
        dwarf.OP.const1s,
        dwarf.OP.pick,
        dwarf.OP.deref_size,
        dwarf.OP.xderef_size,
        => _ = try cur.byte(),
        dwarf.OP.const2u, dwarf.OP.const2s, dwarf.OP.skip, dwarf.OP.bra => _ = try cur.int(u16),
        dwarf.OP.const4u, dwarf.OP.const4s => _ = try cur.int(u32),
        dwarf.OP.const8u, dwarf.OP.const8s => _ = try cur.int(u64),
        dwarf.OP.constu,
        dwarf.OP.plus_uconst,
        dwarf.OP.regx,
        dwarf.OP.piece,
        dwarf.OP.addrx,
        dwarf.OP.constx,
        => _ = try cur.uleb(),
        dwarf.OP.consts, dwarf.OP.fbreg, dwarf.OP.breg0...dwarf.OP.breg31 => _ = try cur.sleb(),
        dwarf.OP.bregx, dwarf.OP.bit_piece => {
            _ = try cur.uleb();
            _ = try cur.sleb();
        },
        else => {},
    }
}

fn addSigned(base: u32, delta: i64) u32 {
    const wrapped: i64 = @as(i64, base) +% delta;
    return @truncate(@as(u64, @bitCast(wrapped)));
}

const test_self = @This();

const var_loc = test_self;
const test_dwarf = std.dwarf;

test "var_loc.classify handles single writable ops and rejects complex or read-only ops" {
    try std.testing.expectEqualDeep(
        var_loc.Location{ .frame = -16 },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.fbreg, 0x70 }, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .in_register = 5 },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{test_dwarf.OP.reg5}, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .register_offset = .{ .reg = 13, .offset = 8 } },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.breg13, 0x08 }, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .address = 0x2200_0100 },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.addr, 0x00, 0x01, 0x00, 0x22 }, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .const_value },
        var_loc.classify(null, null, true, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .optimized_out },
        var_loc.classify(null, null, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .location_list },
        var_loc.classify(test_dwarf.FORM.sec_offset, null, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .composite },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.reg0, test_dwarf.OP.piece, 0x04 }, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .implicit_value },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.lit1, test_dwarf.OP.stack_value }, false, 4),
    );
    try std.testing.expectEqualDeep(
        var_loc.Location{ .read_only = .multi_op },
        var_loc.classify(test_dwarf.FORM.exprloc, &.{ test_dwarf.OP.fbreg, 0x7c, test_dwarf.OP.deref }, false, 4),
    );
}

test "var_loc.frameBaseAddress evaluates register and breg bases" {
    var regs = std.mem.zeroes(unwind.Registers);
    regs[13] = 0x2200_2000;
    try std.testing.expectEqual(
        @as(u32, 0x2200_2000),
        try var_loc.frameBaseAddress(&.{}, &.{test_dwarf.OP.reg13}, regs),
    );
    try std.testing.expectEqual(
        @as(u32, 0x2200_2010),
        try var_loc.frameBaseAddress(&.{}, &.{ test_dwarf.OP.breg13, 0x10 }, regs),
    );
    try std.testing.expectError(error.MissingFrameBase, var_loc.frameBaseAddress(&.{}, &.{}, regs));
    try std.testing.expect(var_loc.reasonText(.missing_frame_base).len > 0);
}
