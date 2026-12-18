//! One instruction as UAL text, in the shape we print it (RA8EMU-253):
//! the mnemonic, one space, then the operands. Registers use the standard UAL names
//! (r9-r12 are sb, sl, fp and ip) and an immediate under ten is decimal, any
//! other is lowercase hex.
const std = @import("std");

pub const names = [16][]const u8{
    "r0", "r1", "r2", "r3", "r4", "r5", "r6", "r7",
    "r8", "sb", "sl", "fp", "ip", "sp", "lr", "pc",
};

/// Condition codes by their four-bit value; 14 is AL.
pub const conds = [15][]const u8{
    "eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc",
    "hi", "ls", "ge", "lt", "gt", "le", "al",
};

/// We print immediates below this in decimal.
pub const decimal_below: u32 = 10;

/// Room for the longest text: a 31-byte mnemonic, a space and a
/// 159-byte operand string (cs_insn holds them in 32 and 160 bytes).
pub const capacity = 192;

pub const Text = struct {
    buffer: [capacity]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Append formatted text; anything past the buffer is dropped.
    pub fn put(self: *Text, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(self.buffer[self.len..], fmt, args) catch return;
        self.len += out.len;
    }

    pub fn reg(self: *Text, r: u4) void {
        self.put("{s}", .{names[r]});
    }

    pub fn imm(self: *Text, value: u32) void {
        if (value < decimal_below) self.put("#{d}", .{value}) else self.put("#0x{x}", .{value});
    }

    /// An immediate we read as signed: one with bit 31 set prints as
    /// its negative, `#-1` or `#-0x7b000000`.
    pub fn signedImm(self: *Text, value: u32) void {
        if (value >> 31 == 0) return self.imm(value);
        const magnitude = 0 -% value;
        if (magnitude < decimal_below) self.put("#-{d}", .{magnitude}) else self.put("#-0x{x}", .{magnitude});
    }

    /// `{r0, r3, lr}`: the registers whose bits are set in `bits`, low first.
    pub fn list(self: *Text, bits: u16) void {
        self.put("{{", .{});
        var first = true;
        for (names, 0..) |name, r| {
            if (bits & (@as(u16, 1) << @intCast(r)) == 0) continue;
            self.put("{s}{s}", .{ if (first) "" else ", ", name });
            first = false;
        }
        self.put("}}", .{});
    }

    /// A branch target: the instruction's address plus 4 plus `offset`.
    pub fn target(self: *Text, address: u32, offset: i32) void {
        self.imm(address +% 4 +% @as(u32, @bitCast(offset)));
    }

    /// `mnemonic rd, rm`.
    pub fn regs2(self: *Text, mnemonic: []const u8, rd: u4, rm: u4) void {
        self.put("{s} {s}, {s}", .{ mnemonic, names[rd], names[rm] });
    }

    /// `mnemonic rd, rn, rm`.
    pub fn regs3(self: *Text, mnemonic: []const u8, rd: u4, rn: u4, rm: u4) void {
        self.put("{s} {s}, {s}, {s}", .{ mnemonic, names[rd], names[rn], names[rm] });
    }
};

/// The low three bits at `at` as a register.
pub fn low(hw: u16, comptime at: u4) u4 {
    return @intCast((hw >> at) & 0x7);
}

const text = @This();

test "registers use the standard UAL names" {
    try std.testing.expectEqualStrings("sb", text.names[9]);
    try std.testing.expectEqualStrings("ip", text.names[12]);
    try std.testing.expectEqualStrings("pc", text.names[15]);
}

test "immediates under ten are decimal and the rest hex" {
    var out: text.Text = .{};
    out.imm(9);
    out.put(" ", .{});
    out.imm(10);
    try std.testing.expectEqualStrings("#9 #0xa", out.slice());
}

test "regs2 and regs3 join operands with a comma and a space" {
    var out: text.Text = .{};
    out.regs3("adds", 0, 1, 13);
    try std.testing.expectEqualStrings("adds r0, r1, sp", out.slice());
    out = .{};
    out.regs2("mov", 8, 14);
    try std.testing.expectEqualStrings("mov r8, lr", out.slice());
}

test "text past the buffer is dropped, not overrun" {
    var out: text.Text = .{};
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        out.put("abcdef", .{});
    }
    try std.testing.expect(out.len <= out.buffer.len);
}

test "low reads three bits at an offset" {
    try std.testing.expectEqual(@as(u4, 5), text.low(0x0028, 3));
}
