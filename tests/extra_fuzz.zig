//! Adversarial PRNG fuzz expansion and regression tests spanning untouched
//! parsers in `src/components/`, `src/interfaces/`, and `src/chip/periph/`.
const std = @import("std");

const ra8 = @import("ra8");

const Button = ra8.components.button.Button;
const C6 = ra8.components.esp_hosted.C6;
const catalog_snapshot = ra8.components.catalog_snapshot;
const dap_framing = ra8.dap.framing;
const dhcp = ra8.components.esp_hosted.dhcp;
const dns = ra8.components.esp_hosted.dns;
const eink = ra8.components.eink;
const endpoint = ra8.components.endpoint;
const esp_frame = ra8.components.esp_hosted.frame;
const esp_rpc = ra8.components.esp_hosted.rpc;
const esp_snapshot = ra8.components.esp_hosted.snapshot;
const eth = ra8.components.esp_hosted.eth;
const fault_schedule = ra8.components.fault.schedule;
const fault_spec = ra8.components.fault.spec;
const fields = ra8.snapshot.fields;
const gdb_packet = ra8.gdb.rsp.packet;
const Gpio = ra8.chip.periph.gpio.Gpio;
const Imu = ra8.components.lsm6dso.Imu;
const input_script = ra8.components.input_script;
const Led = ra8.components.led.Led;
const mram_persist = ra8.chip.periph.mram.persist;
const nor_flash = ra8.components.nor_flash;
const request = ra8.components.request;
const sd_card = ra8.components.sd_card;
const sdhi = ra8.chip.periph.sdhi;
const usb_stick = ra8.components.usb.stick;
const usbip_wire = ra8.usbip.wire;
const vela = ra8.chip.periph.npu.vela;

test "extra_fuzz dns.answer refuses output buffer shorter than header plus question" {
    // Valid DNS A query for "example.com" (12B header + 13B qname + 4B qtype/qclass = 29B).
    var req: [29]u8 = @splat(0);
    req[0] = 0x12;
    req[1] = 0x34;
    req[5] = 1; // qdcount = 1
    @memcpy(req[12..25], "\x07example\x03com\x00");
    req[26] = 1; // QTYPE A
    req[28] = 1; // QCLASS IN

    var tiny_out: [20]u8 = @splat(0);
    try std.testing.expect(dns.answer(&tiny_out, &req, .{}) == null);
}

test "extra_fuzz esp_hosted rpc rejects 10th-byte varint overflow and out-of-range ids" {
    // 10-byte varint where 10th byte has bits > 1 set overflows 64 bits -> Truncated.
    var r: esp_rpc.Reader = .{ .buf = &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02 } };
    try std.testing.expectError(error.Truncated, r.varint());

    // Valid maxInt(u64) 10-byte varint (10th byte == 0x01) still decodes cleanly.
    var ok_r: esp_rpc.Reader = .{ .buf = &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01 } };
    try std.testing.expectEqual(std.math.maxInt(u64), try ok_r.varint());

    // Out-of-range request IDs (< req_base or near maxInt(u32)) return false cleanly.
    var out: [esp_frame.frame_size]u8 = undefined;
    try std.testing.expect(!try esp_rpc.answerFrame(&out, .{ .id = 0, .uid = 1 }));
    try std.testing.expect(!try esp_rpc.answerFrame(&out, .{ .id = std.math.maxInt(u32), .uid = 1 }));
}

test "extra_fuzz esp_hosted and catalog snapshot readPayload stay atomic on bad payloads" {
    const gpa = std.testing.allocator;

    // 1. C6 readPayload with trailing byte must leave target C6 state untouched.
    var src_c6: C6 = .{};
    src_c6.wire.boots_sent = 5;
    src_c6.wire.offset = 3;
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try esp_snapshot.writePayload(&buf.writer, &src_c6);
    try buf.writer.writeByte(0xAA); // trailing garbage

    var dst_c6: C6 = .{};
    dst_c6.wire.boots_sent = 99;
    var cur: fields.Cursor = .{ .bytes = buf.written() };
    try std.testing.expectError(error.BadValue, esp_snapshot.readPayload(&dst_c6, &cur));
    try std.testing.expectEqual(@as(u32, 99), dst_c6.wire.boots_sent);
    try std.testing.expectEqual(@as(usize, 0), dst_c6.wire.offset);

    // 2. catalog_snapshot button with invalid GPIO port must not mutate button.pressed.
    var pins: Gpio = .{};
    var bad_btn: Button = .{ .pressed = true, .link = .{ .pins = &pins, .port = 15, .pin = 1 } };
    buf.clearRetainingCapacity();
    try catalog_snapshot.writePayload(&buf.writer, .button, &bad_btn);
    var dst_btn: Button = .{ .pressed = false, .link = null };
    cur = .{ .bytes = buf.written() };
    try std.testing.expectError(error.BadValue, catalog_snapshot.readPayload(.button, &dst_btn, &pins, &cur));
    try std.testing.expect(!dst_btn.pressed);

    // 3. catalog_snapshot led with trailing byte must leave target LED untouched.
    var src_led: Led = .{ .lit = true, .edges = 42 };
    buf.clearRetainingCapacity();
    try catalog_snapshot.writePayload(&buf.writer, .led, &src_led);
    try buf.writer.writeByte(0x55);
    var dst_led: Led = .{ .lit = false, .edges = 7 };
    cur = .{ .bytes = buf.written() };
    try std.testing.expectError(error.BadValue, catalog_snapshot.readPayload(.led, &dst_led, &pins, &cur));
    try std.testing.expect(!dst_led.lit);
    try std.testing.expectEqual(@as(u32, 7), dst_led.edges);
}

fn fuzzComponents(gpa: std.mem.Allocator, slice: []const u8, rej: *usize) void {
    var dns_out: [64]u8 = undefined;
    if (dns.answer(&dns_out, slice, .{}) == null) rej.* += 1;

    var dhcp_out: [esp_frame.frame_size]u8 = undefined;
    if (!dhcp.answerFrame(&dhcp_out, slice)) rej.* += 1;

    if (eth.ipv4(slice)) |ip| {
        _ = eth.tcp(ip);
    } else rej.* += 1;
    if (eth.udp(slice) == null) rej.* += 1;
    if (esp_frame.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (esp_rpc.tlvData(slice)) |proto| {
        if (esp_rpc.request(proto)) |_| {} else |_| {
            rej.* += 1;
        }
    }
    if (esp_rpc.request(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (endpoint.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (request.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (fault_spec.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (fault_spec.parseMode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (fault_schedule.parseTime(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    var diag: fault_schedule.Diagnostic = .{};
    if (fault_schedule.parse(gpa, slice, &diag)) |sched| {
        sched.deinit(gpa);
    } else |_| {
        rej.* += 1;
    }
    var script: input_script.Script = .{};
    if (script.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (eink.wire.Geometry.parse(slice)) |_| {} else |_| {
        rej.* += 1;
    }
}

fn fuzzSnapshotsAndChip(
    gpa: std.mem.Allocator,
    slice: []const u8,
    words: []const u32,
    rng: std.Random,
    rej: *usize,
) void {
    var pins: Gpio = .{};
    var imu: Imu = .{};
    var cur: fields.Cursor = .{ .bytes = slice };
    if (catalog_snapshot.readPayload(.imu, &imu, &pins, &cur)) |_| {} else |_| {
        rej.* += 1;
    }
    cur = .{ .bytes = slice };
    if (nor_flash.snapshot.read(&cur)) |_| {} else |_| {
        rej.* += 1;
    }
    var stick_target: usb_stick.Target = .{};
    cur = .{ .bytes = slice };
    if (usb_stick.snapshot.read(&cur, &stick_target)) |_| {} else |_| {
        rej.* += 1;
    }
    var spi_card = sd_card.Card.init(gpa);
    defer spi_card.deinit();
    cur = .{ .bytes = slice };
    if (sd_card.snapshot.readSpi(&cur, &spi_card)) |_| {} else |_| {
        rej.* += 1;
    }
    var ctrl = sdhi.Sdhi.init();
    cur = .{ .bytes = slice };
    if (sdhi.snapshot.read(&cur, &ctrl)) |_| {} else |_| {
        rej.* += 1;
    }
    if (mram_persist.decode(gpa, slice)) |dec| {
        var owned = dec;
        owned.deinit();
    } else |_| {
        rej.* += 1;
    }
    if (vela.walk(words)) |_| {} else |_| {
        rej.* += 1;
    }
    if (vela.weights.decode(gpa, slice[0..@min(slice.len, 40)])) |w| {
        gpa.free(w);
    } else |_| {
        rej.* += 1;
    }
    _ = vela.bias.at(slice, rng.uintAtMost(usize, 64));
}

fn fuzzInterfaces(slice: []const u8, rej: *usize) void {
    if (usbip_wire.OpHeader.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (usbip_wire.importBusid(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (usbip_wire.Submit.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (usbip_wire.Unlink.decode(slice)) |_| {} else |_| {
        rej.* += 1;
    }
    if (usbip_wire.command(slice)) |_| {} else |_| {
        rej.* += 1;
    }

    var rsp_buf: [128]u8 = undefined;
    var rsp_reader = gdb_packet.Reader.init(&rsp_buf);
    var dap_dec: dap_framing.Decoder = .{};
    for (slice) |byte| {
        _ = rsp_reader.push(byte);
        if (dap_dec.push(byte)) |_| {} else |_| {
            rej.* += 1;
            break;
        }
    }
}

test "extra_fuzz deterministic 512-case PRNG sweep across components, interfaces, and chip periph" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xE77A_F022_1505_5EED);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    var words: [64]u32 = undefined;
    var rejected: usize = 0;

    for (0..512) |_| {
        const len = rng.uintAtMost(usize, buf.len);
        rng.bytes(buf[0..len]);
        const slice = buf[0..len];
        const wcount = len / 4;
        for (0..wcount) |i| {
            words[i] = std.mem.readInt(u32, slice[i * 4 ..][0..4], .little);
        }
        fuzzComponents(gpa, slice, &rejected);
        fuzzSnapshotsAndChip(gpa, slice, words[0..wcount], rng, &rejected);
        fuzzInterfaces(slice, &rejected);
    }
    try std.testing.expect(rejected > 0);
}
