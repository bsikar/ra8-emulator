//! Standards-compliant PCAP-NG stream encoder (RA8EMU-1453, ADR 0004 D20).
//!
//! Pure `*std.Io.Writer` writer emitting Section Header Blocks (SHB),
//! Interface Description Blocks (IDB, nanosecond `if_tsresol=9`), and
//! Enhanced Packet Blocks (EPB) for Ethernet, Wi-Fi, USB, BLE HCI/LE LL,
//! and CAN-FD SocketCAN captures. Zero host file I/O.
const std = @import("std");

/// Official libpcap / Wireshark LINKTYPE identifiers supported by the lab.
pub const LinkType = enum(u16) {
    ethernet = 1,
    ieee802_11 = 105,
    ieee802_11_radiotap = 127,
    bluetooth_hci_h4 = 201,
    usb_linux_mmapped = 220,
    can_socketcan = 227,
    bluetooth_le_ll = 256,
    usb_2_0 = 288,
};

pub const shb_type: u32 = 0x0A0D_0D0A;
const idb_type: u32 = 0x0000_0001;
const epb_type: u32 = 0x0000_0006;
pub const byte_order_magic: u32 = 0x1A2B_3C4D;
const default_snap_len: u32 = 65535;
const max_interfaces: usize = 16;

const InterfaceDesc = struct {
    link_type: LinkType,
    snap_len: u32 = default_snap_len,
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn name(self: *const InterfaceDesc) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Direction flag for `LINKTYPE_BLUETOOTH_HCI_H4_WITH_PHDR` (201).
const HciDirection = enum(u32) {
    host_to_controller = 0,
    controller_to_host = 1,
};

/// CAN-FD frame metadata for `LINKTYPE_CAN_SOCKETCAN` (227) encoding.
const CanFdPacket = struct {
    can_id: u32,
    extended: bool = false,
    rtr: bool = false,
    fdf: bool = true,
    brs: bool = false,
    esi: bool = false,
    payload: []const u8,
};

/// Round `len` up to the next 32-bit PCAP-NG alignment boundary.
fn pad32(len: usize) usize {
    return (len + 3) & ~@as(usize, 3);
}

/// Write a PCAP-NG Section Header Block (SHB) with optional `shb_userappl`.
pub fn writeSectionHeader(out: *std.Io.Writer, user_appl: []const u8) !void {
    const opt_bytes = optionWireLen(user_appl.len);
    const body_len: usize = 16 + opt_bytes;
    const total_len: u32 = @intCast(12 + body_len);

    try out.writeInt(u32, shb_type, .little);
    try out.writeInt(u32, total_len, .little);
    try out.writeInt(u32, byte_order_magic, .little);
    try out.writeInt(u16, 1, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u64, 0xFFFF_FFFF_FFFF_FFFF, .little);
    if (user_appl.len > 0) {
        try writeOption(out, 4, user_appl);
        try writeEndOfOptions(out);
    }
    try out.writeInt(u32, total_len, .little);
}

/// Write a PCAP-NG Interface Description Block (IDB) with nanosecond timestamps.
fn writeInterfaceDescription(
    out: *std.Io.Writer,
    link_type: LinkType,
    snap_len: u32,
    if_name: []const u8,
) !void {
    const tsresol = [_]u8{9};
    const name_opt = if (if_name.len > 0) 4 + pad32(if_name.len) else 0;
    const ts_opt: usize = 4 + pad32(tsresol.len);
    const end_opt: usize = 4;
    const total_len: u32 = @intCast(12 + 8 + name_opt + ts_opt + end_opt);

    try out.writeInt(u32, idb_type, .little);
    try out.writeInt(u32, total_len, .little);
    try out.writeInt(u16, @backingInt(link_type), .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u32, snap_len, .little);
    if (if_name.len > 0) {
        try writeOption(out, 2, if_name);
    }
    try writeOption(out, 9, &tsresol);
    try writeEndOfOptions(out);
    try out.writeInt(u32, total_len, .little);
}

/// Write a PCAP-NG Enhanced Packet Block (EPB) at `timestamp_ns`.
fn writeEnhancedPacket(
    out: *std.Io.Writer,
    interface_id: u32,
    timestamp_ns: u64,
    packet: []const u8,
    orig_len: u32,
) !void {
    if (packet.len > std.math.maxInt(u32) - 36) return error.PacketTooLarge;
    const cap_len: u32 = @intCast(packet.len);
    const padded = pad32(packet.len);
    const total_len: u32 = @intCast(32 + padded);
    const ts_high: u32 = @intCast(timestamp_ns >> 32);
    const ts_low: u32 = @truncate(timestamp_ns);

    try out.writeInt(u32, epb_type, .little);
    try out.writeInt(u32, total_len, .little);
    try out.writeInt(u32, interface_id, .little);
    try out.writeInt(u32, ts_high, .little);
    try out.writeInt(u32, ts_low, .little);
    try out.writeInt(u32, cap_len, .little);
    try out.writeInt(u32, orig_len, .little);
    try out.writeAll(packet);
    try writeZeros(out, padded - packet.len);
    try out.writeInt(u32, total_len, .little);
}

/// Encode a CAN-FD packet into Wireshark's 72-byte SocketCAN wire format.
pub fn encodeCanFdSocketCan(pkt: CanFdPacket, out_buf: *[72]u8) usize {
    @memset(out_buf, 0);
    var wire_id: u32 = if (pkt.extended) (pkt.can_id & 0x1FFF_FFFF) | 0x8000_0000 else pkt.can_id & 0x7FF;
    if (pkt.rtr and !pkt.fdf) wire_id |= 0x4000_0000;
    std.mem.writeInt(u32, out_buf[0..4], wire_id, .big);

    const copy_len: usize = @min(pkt.payload.len, 64);
    out_buf[4] = @intCast(copy_len);
    var flags: u8 = 0;
    if (pkt.fdf) flags |= 0x04;
    if (pkt.brs) flags |= 0x01;
    if (pkt.esi) flags |= 0x02;
    out_buf[5] = flags;
    @memcpy(out_buf[8 .. 8 + copy_len], pkt.payload[0..copy_len]);
    return if (pkt.fdf) 72 else 16;
}

/// Encode a BLE HCI H4 packet with 4-byte direction pseudo-header (LINKTYPE 201).
fn encodeBleHciH4(
    direction: HciDirection,
    h4_type: u8,
    payload: []const u8,
    out_buf: []u8,
) error{BufferTooSmall}![]const u8 {
    if (out_buf.len < 5 or out_buf.len - 5 < payload.len) return error.BufferTooSmall;
    const need = 5 + payload.len;
    std.mem.writeInt(u32, out_buf[0..4], @backingInt(direction), .big);
    out_buf[4] = h4_type;
    @memcpy(out_buf[5..need], payload);
    return out_buf[0..need];
}

/// Encode a BLE Link Layer packet with 10-byte RF pseudo-header (LINKTYPE 256).
pub fn encodeBleLeLl(
    channel: u8,
    rssi_dbm: i8,
    access_addr: u32,
    pdu: []const u8,
    out_buf: []u8,
) error{BufferTooSmall}![]const u8 {
    if (out_buf.len < 14 or out_buf.len - 14 < pdu.len) return error.BufferTooSmall;
    const need = 14 + pdu.len;
    out_buf[0] = channel;
    out_buf[1] = @bitCast(rssi_dbm);
    out_buf[2] = @bitCast(@as(i8, -95));
    out_buf[3] = 0;
    std.mem.writeInt(u32, out_buf[4..8], access_addr, .little);
    std.mem.writeInt(u16, out_buf[8..10], 0x0406, .little);
    std.mem.writeInt(u32, out_buf[10..14], access_addr, .little);
    @memcpy(out_buf[14..need], pdu);
    return out_buf[0..need];
}

/// Stateful PCAP-NG stream coordinator tracking registered interfaces and header emission.
pub const Stream = struct {
    user_appl: []const u8 = "ra8-emulator-lab",
    interfaces: [max_interfaces]InterfaceDesc = undefined,
    interface_count: usize = 0,
    header_written: bool = false,
    packets_written: u64 = 0,

    pub fn addInterface(self: *Stream, link_type: LinkType, name: []const u8) error{TooManyInterfaces}!u32 {
        if (self.interface_count >= max_interfaces) return error.TooManyInterfaces;
        const id: u32 = @intCast(self.interface_count);
        var desc: InterfaceDesc = .{ .link_type = link_type };
        const n = @min(name.len, desc.name_buf.len);
        @memcpy(desc.name_buf[0..n], name[0..n]);
        desc.name_len = @intCast(n);
        self.interfaces[self.interface_count] = desc;
        self.interface_count += 1;
        return id;
    }

    /// Emit SHB and all registered IDBs to `out` (useful on new TCP client connect).
    pub fn writeHeaders(self: *Stream, out: *std.Io.Writer) !void {
        try writeSectionHeader(out, self.user_appl);
        for (self.interfaces[0..self.interface_count]) |*desc| {
            try writeInterfaceDescription(out, desc.link_type, desc.snap_len, desc.name());
        }
        self.header_written = true;
    }

    /// Emit one EPB to `out`, automatically writing SHB+IDBs first if not yet written.
    pub fn writePacket(
        self: *Stream,
        out: *std.Io.Writer,
        interface_id: u32,
        timestamp_ns: u64,
        packet: []const u8,
    ) !void {
        if (interface_id >= self.interface_count) return error.InvalidInterface;
        if (!self.header_written) {
            try self.writeHeaders(out);
        }
        const snap = self.interfaces[interface_id].snap_len;
        const cap = @min(packet.len, @as(usize, snap));
        const orig_len: u32 = @intCast(@min(packet.len, std.math.maxInt(u32)));
        try writeEnhancedPacket(out, interface_id, timestamp_ns, packet[0..cap], orig_len);
        self.packets_written += 1;
    }
};

fn optionWireLen(payload_len: usize) usize {
    if (payload_len == 0) return 0;
    return 4 + pad32(payload_len) + 4;
}

fn writeOption(out: *std.Io.Writer, code: u16, value: []const u8) !void {
    try out.writeInt(u16, code, .little);
    try out.writeInt(u16, @intCast(value.len), .little);
    try out.writeAll(value);
    try writeZeros(out, pad32(value.len) - value.len);
}

fn writeEndOfOptions(out: *std.Io.Writer) !void {
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
}

fn writeZeros(out: *std.Io.Writer, count: usize) !void {
    const zeros = [_]u8{ 0, 0, 0, 0 };
    if (count > 0) try out.writeAll(zeros[0..count]);
}

test "pcapng stream writes valid SHB, multi-link IDBs, and aligned EPBs" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    var stream: Stream = .{};
    const eth_id = try stream.addInterface(.ethernet, "eth0");
    const wifi_id = try stream.addInterface(.ieee802_11_radiotap, "wlan0");
    const usb_id = try stream.addInterface(.usb_2_0, "usb0");
    const ble_id = try stream.addInterface(.bluetooth_hci_h4, "hci0");
    const can_id = try stream.addInterface(.can_socketcan, "can0");

    try stream.writePacket(&out.writer, eth_id, 1_000_000_005, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x08, 0x00, 0xaa });
    try stream.writePacket(&out.writer, wifi_id, 2_000_000_010, &.{ 0x00, 0x00, 0x08, 0x00, 0x80, 0x00 });
    try stream.writePacket(&out.writer, usb_id, 3_000_000_015, &.{ 0x2d, 0x00, 0x10 });

    var hci_buf: [32]u8 = undefined;
    const hci = try encodeBleHciH4(.host_to_controller, 0x01, &.{ 0x03, 0x0C, 0x00 }, &hci_buf);
    try stream.writePacket(&out.writer, ble_id, 4_000_000_020, hci);

    var can_buf: [72]u8 = undefined;
    const can_len = encodeCanFdSocketCan(.{
        .can_id = 0x123,
        .fdf = true,
        .brs = true,
        .payload = &.{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 },
    }, &can_buf);
    try stream.writePacket(&out.writer, can_id, 5_000_000_025, can_buf[0..can_len]);

    const bytes = out.written();
    try std.testing.expectEqual(@as(usize, 11), try verifyBlockFraming(bytes));
    try std.testing.expectEqual(shb_type, std.mem.readInt(u32, bytes[0..4], .little));
    try std.testing.expectEqual(byte_order_magic, std.mem.readInt(u32, bytes[8..12], .little));
    try std.testing.expectEqual(@as(u64, 5), stream.packets_written);
    try std.testing.expectEqual(@as(usize, 72), can_len);
    try std.testing.expectEqual(@as(u32, 0x123), std.mem.readInt(u32, can_buf[0..4], .big));
    try std.testing.expectEqual(@as(u8, 12), can_buf[4]);
    try std.testing.expectEqual(@as(u8, 0x05), can_buf[5]);
}

test "encodeBleLeLl writes RF pseudo-header and access address" {
    var buf: [64]u8 = undefined;
    const encoded = try encodeBleLeLl(37, -42, 0x8E89_BED6, &.{ 0x00, 0x06, 1, 2, 3, 4, 5, 6 }, &buf);
    try std.testing.expectEqual(@as(usize, 22), encoded.len);
    try std.testing.expectEqual(@as(u8, 37), encoded[0]);
    try std.testing.expectEqual(@as(i8, -42), @as(i8, @bitCast(encoded[1])));
    try std.testing.expectEqual(@as(u32, 0x8E89_BED6), std.mem.readInt(u32, encoded[10..14], .little));
}

fn verifyBlockFraming(bytes: []const u8) !usize {
    var pos: usize = 0;
    var blocks: usize = 0;
    while (pos < bytes.len) {
        try std.testing.expect(pos + 12 <= bytes.len);
        const total = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        try std.testing.expect(total >= 12);
        try std.testing.expectEqual(@as(u32, 0), total % 4);
        try std.testing.expect(pos + total <= bytes.len);
        const trailer = std.mem.readInt(u32, bytes[pos + total - 4 ..][0..4], .little);
        try std.testing.expectEqual(total, trailer);
        pos += total;
        blocks += 1;
    }
    return blocks;
}

test "pcapng BLE encoders reject tiny output buffers cleanly" {
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, encodeBleHciH4(.host_to_controller, 1, "abc", &tiny));
    try std.testing.expectError(error.BufferTooSmall, encodeBleLeLl(37, -60, 0x8E89BED6, "abc", &tiny));
}
