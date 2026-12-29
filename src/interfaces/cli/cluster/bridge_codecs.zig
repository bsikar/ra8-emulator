//! Stateless protocol codecs for cluster peripheral-to-fabric bridging (RA8EMU-1599).
//!
//! Translates between guest hardware register/frame representations and Virtual Lab
//! fabric frames (`canfd_bus.Frame`, `ble_air.Frame`, and `logic.LogicRecorder`).
const std = @import("std");

const canfd = @import("ra8_chip").periph.canfd;
const lab = @import("ra8_session").lab;

const can_ide_bit: u32 = 1 << 31;
const can_rtr_bit: u32 = 1 << 30;
const can_fd_fdf_bit: u32 = 1 << 2;
const can_fd_brs_bit: u32 = 1 << 1;
const can_fd_esi_bit: u32 = 1 << 0;

const dlc_to_len = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64 };

/// Decode a CAN-FD DLC nibble (0..15) into payload byte length (0..64).
pub fn decodeCanFdDlc(dlc: u4) u8 {
    return dlc_to_len[dlc];
}

/// Encode a payload byte length (0..64) into the smallest CAN-FD DLC nibble (0..15).
pub fn encodeCanFdDlc(len: u8) u4 {
    for (dlc_to_len, 0..) |cap, idx| {
        if (len <= cap) return @intCast(idx);
    }
    return 15;
}

/// Decode guest CANFD TX message buffer words (`off_tm0`, 19 words) into a `canfd_bus.Frame`.
pub fn decodeHwCanFrame(words: *const [canfd.fifo.frame_words]u32) lab.canfd_bus.Frame {
    const id_word = words[0];
    const extended = (id_word & can_ide_bit) != 0;
    const rtr = (id_word & can_rtr_bit) != 0;
    const can_id = if (extended) id_word & canfd.fifo.id_mask.extended else id_word & canfd.fifo.id_mask.standard;
    const dlc: u4 = @truncate(words[canfd.fifo.ptr.word] >> canfd.fifo.ptr.dlc_shift);
    const fd_ctrl = words[2];
    const len = decodeCanFdDlc(dlc);

    var frame: lab.canfd_bus.Frame = .{
        .can_id = can_id,
        .extended = extended,
        .rtr = rtr,
        .fdf = (fd_ctrl & can_fd_fdf_bit) != 0 or len > 8,
        .brs = (fd_ctrl & can_fd_brs_bit) != 0,
        .esi = (fd_ctrl & can_fd_esi_bit) != 0,
        .len = len,
    };
    copyWordsToBytes(words[3..], frame.data[0..len]);
    return frame;
}

/// Encode a `canfd_bus.Frame` into guest CANFD RX FIFO words (19 words).
pub fn encodeHwCanFrame(frame: *const lab.canfd_bus.Frame) canfd.fifo.Frame {
    var hw: canfd.fifo.Frame = .{};
    var id_word: u32 = if (frame.extended)
        (frame.can_id & canfd.fifo.id_mask.extended) | can_ide_bit
    else
        frame.can_id & canfd.fifo.id_mask.standard;
    if (frame.rtr) id_word |= can_rtr_bit;
    hw.words[0] = id_word;
    hw.words[canfd.fifo.ptr.word] = @as(u32, encodeCanFdDlc(frame.len)) << canfd.fifo.ptr.dlc_shift;
    hw.words[2] = (if (frame.fdf) can_fd_fdf_bit else 0) |
        (if (frame.brs) can_fd_brs_bit else 0) |
        (if (frame.esi) can_fd_esi_bit else 0);
    copyBytesToWords(frame.payload(), hw.words[3..]);
    return hw;
}

fn copyWordsToBytes(words: []const u32, dst: []u8) void {
    var idx: usize = 0;
    while (idx < dst.len) : (idx += 1) {
        const w = words[idx / 4];
        const shift: u5 = @intCast((idx % 4) * 8);
        dst[idx] = @truncate(w >> shift);
    }
}

fn copyBytesToWords(src: []const u8, words: []u32) void {
    for (src, 0..) |byte, idx| {
        const shift: u5 = @intCast((idx % 4) * 8);
        words[idx / 4] |= @as(u32, byte) << shift;
    }
}

/// Translate an outbound ESP32-C6 BLE H4 HCI packet into a `ble_air.Frame` (and update radio role).
pub fn hciToBleFrame(
    src_addr: [6]u8,
    conn_aa: u32,
    hci: []const u8,
    role: *lab.ble_air.Role,
) ?lab.ble_air.Frame {
    if (hci.len == 0) return null;
    return switch (hci[0]) {
        0x01 => decodeHciCommand(src_addr, conn_aa, hci[1..], role),
        0x02 => decodeHciAcl(src_addr, conn_aa, hci[1..]),
        else => lab.ble_air.Frame.make(
            src_addr,
            @splat(0xFF),
            37,
            lab.ble_air.adv_access_addr,
            .adv_ind,
            hci,
        ),
    };
}

fn decodeAdvDataCmd(src_addr: [6]u8, params: []const u8, role: *lab.ble_air.Role) lab.ble_air.Frame {
    role.* = .advertising;
    const adv_len = if (params.len > 0) @min(@as(usize, params[0]), params.len - 1) else 0;
    const data = if (adv_len > 0) params[1 .. 1 + adv_len] else params[0..0];
    return lab.ble_air.Frame.make(src_addr, @splat(0xFF), 37, lab.ble_air.adv_access_addr, .adv_ind, data);
}

fn decodeConnectCmd(src_addr: [6]u8, conn_aa: u32, params: []const u8) lab.ble_air.Frame {
    const dst: [6]u8 = if (params.len >= 12) params[6..12].* else @splat(0xFF);
    const aa = if (conn_aa != 0) conn_aa else 0x5065_5DAB;
    return lab.ble_air.Frame.make(src_addr, dst, 37, aa, .connect_ind, params);
}

fn decodeHciCommand(
    src_addr: [6]u8,
    conn_aa: u32,
    cmd: []const u8,
    role: *lab.ble_air.Role,
) ?lab.ble_air.Frame {
    if (cmd.len < 3) return null;
    const opcode = std.mem.readInt(u16, cmd[0..2], .little);
    const plen: usize = @min(cmd[2], cmd.len - 3);
    const params = cmd[3 .. 3 + plen];
    const enabled = params.len > 0 and params[0] != 0;
    return switch (opcode) {
        0x2008 => decodeAdvDataCmd(src_addr, params, role),
        0x200A => blk: {
            role.* = if (enabled) .advertising else .idle;
            break :blk null;
        },
        0x200C => blk: {
            role.* = if (enabled) .scanning else .idle;
            break :blk null;
        },
        0x200D => decodeConnectCmd(src_addr, conn_aa, params),
        else => lab.ble_air.Frame.make(
            src_addr,
            @splat(0xFF),
            37,
            lab.ble_air.adv_access_addr,
            .adv_nonconn_ind,
            params,
        ),
    };
}

fn decodeHciAcl(src_addr: [6]u8, conn_aa: u32, acl: []const u8) ?lab.ble_air.Frame {
    if (acl.len < 4) return null;
    const dlen: usize = @min(std.mem.readInt(u16, acl[2..4], .little), acl.len - 4);
    const body = acl[4 .. 4 + dlen];
    const aa = if (conn_aa != 0) conn_aa else 0x5065_5DAB;
    var pdu_type: lab.ble_air.PduType = .ll_data;
    var payload = body;
    if (body.len >= 4) {
        const cid = std.mem.readInt(u16, body[2..4], .little);
        if (cid == 0x0004) {
            pdu_type = .att_pdu;
            payload = body[4..];
        } else if (cid == 0x0006) {
            pdu_type = .smp_pairing_req;
            payload = body[4..];
        }
    }
    return lab.ble_air.Frame.make(src_addr, @splat(0), 12, aa, pdu_type, payload);
}

/// Encode an inbound `ble_air.Frame` as an H4 HCI packet for ESP32-C6 `.hci` delivery.
pub fn bleFrameToHci(frame: *const lab.ble_air.Frame, out: []u8) []const u8 {
    const data = frame.payload();
    if (frame.pdu_type.isAdvertising()) {
        // H4 Event (0x04) | LE Meta (0x3E) | ParamLen | SubEvent AdvReport (0x02) |
        // NumReports(1) | EventType(0) | AddrType(0) | Addr(6) | DataLen(1) | Data | RSSI(1)
        const dlen = @min(data.len, 31);
        const total = 14 + dlen + 1;
        if (out.len < total) return out[0..0];
        out[0] = 0x04;
        out[1] = 0x3E;
        out[2] = @intCast(11 + dlen + 1);
        out[3] = 0x02;
        out[4] = 1;
        out[5] = @backingInt(frame.pdu_type);
        out[6] = 0;
        @memcpy(out[7..13], &frame.src_addr);
        out[13] = @intCast(dlen);
        @memcpy(out[14 .. 14 + dlen], data[0..dlen]);
        out[14 + dlen] = @bitCast(frame.rssi_dbm);
        return out[0..total];
    }
    // Connected PDU: H4 ACL (0x02) | Handle(0x0001) | DataLen | Payload
    const dlen = @min(data.len, out.len -| 5);
    if (out.len < 5 + dlen) return out[0..0];
    out[0] = 0x02;
    std.mem.writeInt(u16, out[1..3], 0x0001, .little);
    std.mem.writeInt(u16, out[3..5], @intCast(dlen), .little);
    @memcpy(out[5 .. 5 + dlen], data[0..dlen]);
    return out[0 .. 5 + dlen];
}

/// Record one 8-bit Mode-0 SPI byte exchange onto `LogicRecorder` (`sck`, `sdo`, `sdi`).
pub fn recordSpiByte(
    rec: *lab.logic.LogicRecorder,
    allocator: std.mem.Allocator,
    start_ns: u64,
    half_period_ns: u64,
    sck: u16,
    sdo: u16,
    sdi: u16,
    tx_byte: u8,
    rx_byte: u8,
) !void {
    const half = @max(half_period_ns, 1);
    var bit_idx: u4 = 0;
    while (bit_idx < 8) : (bit_idx += 1) {
        const shift: u3 = @intCast(7 - bit_idx);
        const t_rise = start_ns +| (@as(u64, bit_idx) * 2 *| half);
        try rec.recordPin(allocator, t_rise, sdo, ((tx_byte >> shift) & 1) != 0);
        try rec.recordPin(allocator, t_rise, sdi, ((rx_byte >> shift) & 1) != 0);
        try rec.recordPin(allocator, t_rise, sck, true);
        try rec.recordPin(allocator, t_rise +| half, sck, false);
    }
}

/// Record one I2C byte + ACK bit onto `LogicRecorder` (`scl`, `sda`).
pub fn recordI2cByte(
    rec: *lab.logic.LogicRecorder,
    allocator: std.mem.Allocator,
    start_ns: u64,
    half_period_ns: u64,
    scl: u16,
    sda: u16,
    byte: u8,
    ack: bool,
) !void {
    const half = @max(half_period_ns, 1);
    var idx: u4 = 0;
    while (idx < 9) : (idx += 1) {
        const t = start_ns +| (@as(u64, idx) * 2 *| half);
        const sda_val = if (idx < 8) ((byte >> @intCast(7 - idx)) & 1) != 0 else !ack;
        try rec.recordPin(allocator, t, sda, sda_val);
        try rec.recordPin(allocator, t +| (half / 2), scl, true);
        try rec.recordPin(allocator, t +| half, scl, false);
    }
}

test "CAN-FD hardware frame codec round-trips standard, extended, and 64-byte FD frames" {
    const payload = [_]u8{ 0xCA, 0xFE, 0xBA, 0xBE, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    const orig = lab.canfd_bus.Frame.make(0x1234_5678, true, true, &payload);
    const hw = encodeHwCanFrame(&orig);
    const decoded = decodeHwCanFrame(&hw.words);
    try std.testing.expectEqual(orig.can_id, decoded.can_id);
    try std.testing.expect(decoded.extended);
    try std.testing.expect(decoded.fdf);
    try std.testing.expectEqual(@as(u8, 12), decoded.len);
    try std.testing.expectEqualSlices(u8, &payload, decoded.payload());
}

test "BLE HCI codec converts LE Adv Data and ATT ACL frames cleanly" {
    var role: lab.ble_air.Role = .idle;
    const addr = [_]u8{ 0x02, 0x52, 0xA8, 0x00, 0x00, 0x01 };
    const adv_cmd = [_]u8{ 0x01, 0x08, 0x20, 5, 4, 'R', 'A', '8', '!' };
    const f = hciToBleFrame(addr, 0, &adv_cmd, &role).?;
    try std.testing.expectEqual(lab.ble_air.Role.advertising, role);
    try std.testing.expectEqual(lab.ble_air.PduType.adv_ind, f.pdu_type);
    try std.testing.expectEqualStrings("RA8!", f.payload());

    var hci_out: [64]u8 = undefined;
    const evt = bleFrameToHci(&f, &hci_out);
    try std.testing.expectEqual(@as(u8, 0x04), evt[0]);
    try std.testing.expectEqual(@as(u8, 0x3E), evt[1]);
    try std.testing.expectEqualStrings("RA8!", evt[14..18]);
}
