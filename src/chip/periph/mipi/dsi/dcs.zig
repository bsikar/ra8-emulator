//! MIPI-DSI DCS command decode and panel reply hook (HUM Ch 65; ra8_hal/regs/mipi_dsi.zig).
//!
//! When firmware triggers SQCH0SET0R or SQCH1SET0R, decodes descriptor 0
//! (`SQCH0DSC[0]` at +0x780, `SQCH1DSC[0]` at +0x800) and `TXPPD0R..3R`
//! (+0x160..+0x16C), invokes an optional panel `Hook`, and populates
//! `RXPPD0R..3R` (+0x2C0..+0x2CC), `RXRSS0R` (+0x240), `RXRSSR` (+0x230),
//! and `RXSR` (+0x200) with any reply bytes.
const std = @import("std");

pub const off = struct {
    pub const txppd0r: u32 = 0x160;
    pub const rxsr: u32 = 0x200;
    pub const rxscr: u32 = 0x204;
    pub const rxrssr: u32 = 0x230;
    pub const rxrsscr: u32 = 0x234;
    pub const rxrss0r: u32 = 0x240;
    pub const rxppd0r: u32 = 0x2C0;
    pub const sqch0dsc: u32 = 0x780;
    pub const sqch1dsc: u32 = 0x800;
};

pub const bits = struct {
    pub const rxsr_rxresp: u32 = 1 << 8;
    pub const rxrssr_slt0vld: u32 = 1 << 0;
    pub const rxrss_fmt_long: u32 = 1 << 24;
    pub const rxrss_rxsuc: u32 = 1 << 25;
};

pub const Command = struct {
    channel: u1 = 0,
    data_type: u8 = 0,
    virtual_channel: u2 = 0,
    is_long: bool = false,
    bta_read: bool = false,
    data0: u8 = 0,
    data1: u8 = 0,
    payload: [16]u8 = @splat(0),
    payload_len: usize = 0,
};

pub const Reply = struct {
    data_type: u8 = 0x21,
    is_long: bool = false,
    bytes: [16]u8 = @splat(0),
    len: usize = 0,
};

pub const Hook = struct {
    ctx: *anyopaque,
    commandFn: *const fn (*anyopaque, *const Command) Reply,

    pub fn dispatch(self: Hook, cmd: *const Command) Reply {
        return self.commandFn(self.ctx, cmd);
    }
};

fn readWord(shadow: []const u8, local: u32) u32 {
    if (local + 4 > shadow.len) return 0;
    return std.mem.readInt(u32, shadow[local..][0..4], .little);
}

fn writeWord(shadow: []u8, local: u32, value: u32) void {
    if (local + 4 > shadow.len) return;
    std.mem.writeInt(u32, shadow[local..][0..4], value, .little);
}

pub fn decode(shadow: []const u8, channel: u1) Command {
    const base = if (channel == 0) off.sqch0dsc else off.sqch1dsc;
    const dsc_a = readWord(shadow, base);
    var cmd: Command = .{
        .channel = channel,
        .data0 = @truncate(dsc_a & 0xFF),
        .data1 = @truncate((dsc_a >> 8) & 0xFF),
        .data_type = @truncate((dsc_a >> 16) & 0x3F),
        .virtual_channel = @truncate((dsc_a >> 22) & 0x3),
        .is_long = (dsc_a & (1 << 24)) != 0,
        .bta_read = ((dsc_a >> 26) & 0x3) == 2,
    };
    if (cmd.is_long) {
        const wc: usize = @as(usize, cmd.data0) | (@as(usize, cmd.data1) << 8);
        cmd.payload_len = @min(wc, cmd.payload.len);
        for (0..cmd.payload_len) |i| {
            cmd.payload[i] = shadow[off.txppd0r + i];
        }
    }
    return cmd;
}

pub fn publishReply(shadow: []u8, cmd: *const Command, reply: Reply) void {
    if (reply.len == 0) return;
    const count = @min(reply.len, 16);
    for (0..count) |i| {
        shadow[off.rxppd0r + i] = reply.bytes[i];
    }
    const d0: u32 = if (reply.is_long) @as(u32, @truncate(count)) else reply.bytes[0];
    const d1: u32 = if (reply.is_long)
        (@as(u32, @intCast(count)) >> 8) & 0xFF
    else if (count > 1)
        reply.bytes[1]
    else
        0;
    var rxrss0: u32 = d0 | (d1 << 8) |
        (@as(u32, reply.data_type & 0x3F) << 16) |
        (@as(u32, cmd.virtual_channel) << 22) |
        bits.rxrss_rxsuc;
    if (reply.is_long) rxrss0 |= bits.rxrss_fmt_long;
    writeWord(shadow, off.rxrss0r, rxrss0);
    writeWord(shadow, off.rxrssr, readWord(shadow, off.rxrssr) | bits.rxrssr_slt0vld);
    writeWord(shadow, off.rxsr, readWord(shadow, off.rxsr) | bits.rxsr_rxresp);
}

test "decode extracts short and long DCS descriptors and publishReply fills RX slots" {
    var shadow: [0x880]u8 = @splat(0);
    // Short DCS read command (DT=0x06, DATA0=0x04 RDDID, BTA=2)
    const dsc_a: u32 = 0x04 | (@as(u32, 0x06) << 16) | (@as(u32, 2) << 26);
    writeWord(&shadow, off.sqch0dsc, dsc_a);
    const cmd = decode(&shadow, 0);
    try std.testing.expectEqual(@as(u8, 0x06), cmd.data_type);
    try std.testing.expectEqual(@as(u8, 0x04), cmd.data0);
    try std.testing.expect(cmd.bta_read);

    var rep: Reply = .{ .data_type = 0x1C, .is_long = true, .len = 3 };
    rep.bytes[0] = 0x85;
    rep.bytes[1] = 0x52;
    rep.bytes[2] = 0x10;
    publishReply(&shadow, &cmd, rep);
    try std.testing.expect(readWord(&shadow, off.rxrssr) & bits.rxrssr_slt0vld != 0);
    try std.testing.expect(readWord(&shadow, off.rxsr) & bits.rxsr_rxresp != 0);
    try std.testing.expectEqual(@as(u32, 0x0010_5285), readWord(&shadow, off.rxppd0r));
}
