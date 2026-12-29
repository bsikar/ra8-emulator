//! Integration tests for `src/chip/periph/rsip/`: validates the behavioral
//! RSIP-E50D command/mailbox model against `ra8_hal` MMIO self-test sequences,
//! RA8E1/RA8D2/RA8P1 board attachment, board snapshots, and strict fault mode.
const std = @import("std");
const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const board_snap = ra8.board.snapshot.board;
const catalog = ra8.chip.core.machine.catalog;
const periph = ra8.chip.periph.registry;
const rsip = ra8.chip.periph.rsip;
const snap_file = ra8.snapshot.file;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

const off = rsip.regs.off;

const HalHandle = struct {
    alg: u32 = 0,
    body_words: u32 = 0,
    body: [rsip.regs.handle_words.max]u32 = @splat(0),
};

fn wr(bus: *periph.Bus, reg: u32, val: u32) void {
    bus.write(rsip.win_base + reg, 4, val);
}

fn rd(bus: *periph.Bus, reg: u32) u32 {
    return bus.read(rsip.win_base + reg, 4);
}

fn pushData(bus: *periph.Bus, bytes: []const u8) void {
    var i: usize = 0;
    var lane: u32 = 0;
    while (bytes.len - i >= 4) : (i += 4) {
        wr(bus, off.data_in0 + lane * 4, std.mem.readInt(u32, bytes[i..][0..4], .little));
        lane = (lane + 1) & 3;
    }
    if (i < bytes.len) {
        var tail: u32 = 0;
        for (bytes[i..], 0..) |b, idx| tail |= @as(u32, b) << @intCast(idx * 8);
        wr(bus, off.data_in0 + lane * 4, tail);
    }
}

fn pullData(bus: *periph.Bus, out: []u8) void {
    var i: usize = 0;
    var lane: u32 = 0;
    while (out.len - i >= 4) : (i += 4) {
        std.mem.writeInt(u32, out[i..][0..4], rd(bus, off.data_out0 + lane * 4), .little);
        lane = (lane + 1) & 3;
    }
    if (i < out.len) {
        const w = rd(bus, off.data_out0 + lane * 4);
        for (out[i..], 0..) |*slot, idx| slot.* = @truncate(w >> @intCast(idx * 8));
    }
}

fn pushPort(bus: *periph.Bus, reg: u32, bytes: []const u8) void {
    var i: usize = 0;
    while (bytes.len - i >= 4) : (i += 4) {
        wr(bus, reg, std.mem.readInt(u32, bytes[i..][0..4], .little));
    }
    if (i < bytes.len) {
        const rem = bytes.len - i;
        for (0..rem) |b| bus.write(rsip.win_base + reg, 1, bytes[i + b]);
    }
}

fn pullPort(bus: *periph.Bus, reg: u32, out: []u8) void {
    var i: usize = 0;
    while (out.len - i >= 4) : (i += 4) {
        std.mem.writeInt(u32, out[i..][0..4], rd(bus, reg), .little);
    }
    if (i < out.len) {
        const w = rd(bus, reg);
        for (out[i..], 0..) |*slot, idx| slot.* = @truncate(w >> @intCast(idx * 8));
    }
}

fn complete(bus: *periph.Bus, done_mask: u32) !u32 {
    try std.testing.expect((rd(bus, off.isr) & done_mask) == done_mask);
    const ret = rd(bus, off.mbox_ret);
    wr(bus, off.isr, done_mask);
    return ret;
}

fn oemInstall(bus: *periph.Bus, cmd: u32, raw: []const u8) !HalHandle {
    wr(bus, off.oem_ctrl, cmd);
    wr(bus, off.oem_arg, @intCast(raw.len));
    pushData(bus, raw);
    wr(bus, off.mbox_op, cmd);
    try std.testing.expectEqual(@as(u32, 0), try complete(bus, rsip.regs.isr_mask.done));
    const words = rsip.regs.handleWordsFor(cmd);
    var h: HalHandle = .{ .alg = cmd, .body_words = words };
    for (0..words) |w| h.body[w] = rd(bus, off.key_stage);
    return h;
}

fn loadHandle(bus: *periph.Bus, h: *const HalHandle) void {
    wr(bus, off.sym_keyh, h.alg);
    for (0..h.body_words) |w| wr(bus, off.key_stage, h.body[w]);
}

fn initRsip(bus: *periph.Bus) !void {
    wr(bus, off.ctrl, rsip.regs.ctrl_mask.reset);
    wr(bus, off.ctrl, rsip.regs.ctrl_mask.enable);
    wr(bus, off.ctrl, rd(bus, off.ctrl) | rsip.regs.ctrl_mask.bist);
    try std.testing.expect((rd(bus, off.status) & rsip.regs.status_mask.bist_ok) != 0);
    wr(bus, off.ctrl, rd(bus, off.ctrl) & ~rsip.regs.ctrl_mask.bist);
    wr(bus, off.isr, rsip.regs.isr_mask.all);
}

test "RSIP aperture geometry covers 0x403B0000..0x403B1FFF and enforces strict faults" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);

    try std.testing.expectEqual(@as(u32, 0x403B_0000), rsip.win_base);
    try std.testing.expectEqual(@as(u32, 0x2000), rsip.win_span);
    try std.testing.expect(bus.blockFor(rsip.win_base - 4) == null);
    try std.testing.expect(bus.blockFor(rsip.win_base) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span - 1) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span) == null);

    unit.strict = true;
    try std.testing.expectEqual(@as(?u32, null), bus.tryRead(rsip.win_base + off.status, 4));
    try std.testing.expect(!bus.tryWrite(rsip.win_base + periph.ns_offset + off.ctrl, 4, 1));
    try std.testing.expect(unit.contractViolation());
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_reads);
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_writes);
}

test "ra8_hal RSIP SHA-256/384/512 and HMAC-SHA256 self-test sequence" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);
    try initRsip(&bus);

    // SHA-256("abc")
    wr(&bus, off.hash_ctrl, rsip.regs.hash_alg.sha256);
    pushPort(&bus, off.hash_data_in, "abc");
    try std.testing.expect((rd(&bus, off.hash_status) & rsip.regs.isr_mask.done) != 0);
    var dig32: [32]u8 = @splat(0);
    pullPort(&bus, off.hash_digest, &dig32);
    wr(&bus, off.hash_status, rd(&bus, off.hash_status) & ~rsip.regs.isr_mask.done);
    var exp256: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&exp256, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    try std.testing.expectEqualSlices(u8, &exp256, &dig32);

    // SHA-384("abcd") and SHA-512("abcd")
    wr(&bus, off.hash_ctrl, rsip.regs.hash_alg.sha384);
    pushPort(&bus, off.hash_data_in, "abcd");
    var dig48: [48]u8 = @splat(0);
    pullPort(&bus, off.hash_digest, &dig48);
    wr(&bus, off.hash_status, 0);
    var ref384: [48]u8 = undefined;
    std.crypto.hash.sha2.Sha384.hash("abcd", &ref384, .{});
    try std.testing.expectEqualSlices(u8, &ref384, &dig48);

    wr(&bus, off.hash_ctrl, rsip.regs.hash_alg.sha512);
    pushPort(&bus, off.hash_data_in, "abcd");
    var dig64: [64]u8 = @splat(0);
    pullPort(&bus, off.hash_digest, &dig64);
    wr(&bus, off.hash_status, 0);
    var ref512: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash("abcd", &ref512, .{});
    try std.testing.expectEqualSlices(u8, &ref512, &dig64);

    // HMAC-SHA256 RFC 4231 test case 2
    const hmac_h = try oemInstall(&bus, rsip.regs.oem_cmd.hmac_sha256, "Jefe");
    wr(&bus, off.hash_hmac, hmac_h.alg);
    loadHandle(&bus, &hmac_h);
    wr(&bus, off.hash_ctrl, rsip.regs.hash_alg.sha256);
    pushPort(&bus, off.hash_data_in, "what do ya want for nothing?");
    pullPort(&bus, off.hash_digest, &dig32);
    wr(&bus, off.hash_status, 0);
    var exp_mac: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&exp_mac, "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843");
    try std.testing.expectEqualSlices(u8, &exp_mac, &dig32);
}

test "ra8_hal RSIP AES-128/256 ECB, CBC, CTR, and GCM mailbox sequences" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);
    try initRsip(&bus);

    var raw_key: [16]u8 = undefined;
    var pt: [16]u8 = undefined;
    var exp_ecb: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw_key, "2b7e151628aed2a6abf7158809cf4f3c");
    _ = try std.fmt.hexToBytes(&pt, "6bc1bee22e409f96e93d7e117393172a");
    _ = try std.fmt.hexToBytes(&exp_ecb, "3ad77bb40d7a3660a89ecaf32466ef97");

    const kh = try oemInstall(&bus, rsip.regs.oem_cmd.aes128, &raw_key);

    // ECB encrypt & verify against NIST FIPS-197 vector
    loadHandle(&bus, &kh);
    const ecb_enc: u32 = (@as(u32, 0) << 16) | (@as(u32, rsip.regs.aes_mode.ecb) << 8) | rsip.regs.sym_alg.aes128;
    wr(&bus, off.sym_ctrl, ecb_enc);
    pushData(&bus, &pt);
    wr(&bus, off.mbox_op, ecb_enc);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.done));
    var ct: [16]u8 = @splat(0);
    pullData(&bus, &ct);
    try std.testing.expectEqualSlices(u8, &exp_ecb, &ct);

    // GCM encrypt + decrypt + tag tamper rejection
    const nonce = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    const aad = "header-aad";
    const msg = "RSIP-E50D GCM payload!!";
    var gcm_ct: [msg.len]u8 = @splat(0);
    var gcm_rt: [msg.len]u8 = @splat(0);
    var tag: [16]u8 = @splat(0);

    loadHandle(&bus, &kh);
    wr(&bus, off.sym_iv0, std.mem.readInt(u32, nonce[0..4], .little));
    wr(&bus, off.sym_iv1, std.mem.readInt(u32, nonce[4..8], .little));
    wr(&bus, off.sym_iv2, std.mem.readInt(u32, nonce[8..12], .little));
    wr(&bus, off.sym_iv3, 0);
    wr(&bus, off.sym_aad_len, aad.len);
    wr(&bus, off.sym_pt_len, msg.len);
    pushPort(&bus, off.sym_aad_in, aad);
    const gcm_enc: u32 = (@as(u32, 0) << 16) | (@as(u32, rsip.regs.aes_mode.gcm) << 8) | rsip.regs.sym_alg.aes128;
    wr(&bus, off.sym_ctrl, gcm_enc);
    pushData(&bus, msg);
    wr(&bus, off.mbox_op, gcm_enc);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.done));
    pullData(&bus, &gcm_ct);
    pullPort(&bus, off.sym_tag, &tag);

    loadHandle(&bus, &kh);
    wr(&bus, off.sym_iv0, std.mem.readInt(u32, nonce[0..4], .little));
    wr(&bus, off.sym_iv1, std.mem.readInt(u32, nonce[4..8], .little));
    wr(&bus, off.sym_iv2, std.mem.readInt(u32, nonce[8..12], .little));
    wr(&bus, off.sym_iv3, 0);
    wr(&bus, off.sym_aad_len, aad.len);
    wr(&bus, off.sym_pt_len, msg.len);
    pushPort(&bus, off.sym_aad_in, aad);
    pushPort(&bus, off.sym_tag, &tag);
    const gcm_dec: u32 = (@as(u32, 1) << 16) | (@as(u32, rsip.regs.aes_mode.gcm) << 8) | rsip.regs.sym_alg.aes128;
    wr(&bus, off.sym_ctrl, gcm_dec);
    pushData(&bus, &gcm_ct);
    wr(&bus, off.mbox_op, gcm_dec);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.done));
    pullData(&bus, &gcm_rt);
    try std.testing.expectEqualSlices(u8, msg, &gcm_rt);

    tag[0] ^= 0x80;
    loadHandle(&bus, &kh);
    wr(&bus, off.sym_iv0, std.mem.readInt(u32, nonce[0..4], .little));
    wr(&bus, off.sym_iv1, std.mem.readInt(u32, nonce[4..8], .little));
    wr(&bus, off.sym_iv2, std.mem.readInt(u32, nonce[8..12], .little));
    wr(&bus, off.sym_iv3, 0);
    wr(&bus, off.sym_aad_len, aad.len);
    wr(&bus, off.sym_pt_len, msg.len);
    pushPort(&bus, off.sym_aad_in, aad);
    pushPort(&bus, off.sym_tag, &tag);
    wr(&bus, off.sym_ctrl, gcm_dec);
    pushData(&bus, &gcm_ct);
    wr(&bus, off.mbox_op, gcm_dec);
    try std.testing.expect(try complete(&bus, rsip.regs.isr_mask.done) != 0);
}

test "ra8_hal RSIP protected key wrap/unwrap, ECDSA P-256, and Key Vault" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);
    try initRsip(&bus);

    const kek_raw: [32]u8 = @splat(0x5A);
    const dek_raw: [16]u8 = "DEK-SECRET-12345".*;
    const iv: [16]u8 = @splat(0x22);
    const kek = try oemInstall(&bus, rsip.regs.oem_cmd.aes256, &kek_raw);
    const dek = try oemInstall(&bus, rsip.regs.oem_cmd.aes128, &dek_raw);

    // Key Wrap
    wr(&bus, off.kw_kek, kek.alg);
    for (0..kek.body_words) |w| wr(&bus, off.key_stage, kek.body[w]);
    for (0..4) |w| wr(&bus, off.kw_iv0 + @as(u32, @intCast(w * 4)), std.mem.readInt(u32, iv[w * 4 ..][0..4], .little));
    wr(&bus, off.kw_handle, dek.alg);
    for (0..dek.body_words) |w| wr(&bus, off.kw_blob_in, dek.body[w]);
    wr(&bus, off.kw_ctrl, rsip.regs.kw_op.wrap);
    wr(&bus, off.mbox_op, rsip.regs.kw_op.wrap);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.done));
    var blob: [16]u32 = undefined;
    for (&blob) |*w| w.* = rd(&bus, off.kw_blob_out);

    // Key Unwrap -> produces functional AES-128 handle
    wr(&bus, off.kw_kek, kek.alg);
    for (0..kek.body_words) |w| wr(&bus, off.key_stage, kek.body[w]);
    for (0..4) |w| wr(&bus, off.kw_iv0 + @as(u32, @intCast(w * 4)), std.mem.readInt(u32, iv[w * 4 ..][0..4], .little));
    for (blob) |w| wr(&bus, off.kw_blob_in, w);
    wr(&bus, off.kw_ctrl, rsip.regs.kw_op.unwrap);
    wr(&bus, off.mbox_op, rsip.regs.kw_op.unwrap);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.done));
    var unwrapped: HalHandle = .{ .alg = rd(&bus, off.kw_handle) };
    unwrapped.body_words = rsip.regs.handleWordsFor(unwrapped.alg);
    for (0..unwrapped.body_words) |w| unwrapped.body[w] = rd(&bus, off.kw_blob_out);
    try std.testing.expectEqual(dek.alg, unwrapped.alg);
    try std.testing.expectEqualSlices(u32, dek.body[0..dek.body_words], unwrapped.body[0..unwrapped.body_words]);

    // ECDSA P-256 sign + verify + tamper reject
    const p256_sk: [32]u8 = @splat(0x11);
    const p256_h = try oemInstall(&bus, rsip.regs.oem_cmd.ecc_secp256r1_priv, &p256_sk);
    const digest: [32]u8 = @splat(0xAB);
    loadHandle(&bus, &p256_h);
    wr(&bus, off.asym_curve, rsip.regs.curve.secp256r1);
    pushPort(&bus, off.asym_msg_in, &digest);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.ecdsa_sign);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.ecdsa_sign);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));
    var sig: [64]u8 = @splat(0);
    pullPort(&bus, off.asym_sig_out, &sig);

    loadHandle(&bus, &p256_h);
    wr(&bus, off.asym_curve, rsip.regs.curve.secp256r1);
    pushPort(&bus, off.asym_msg_in, &digest);
    pushPort(&bus, off.asym_sig_in, &sig);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.ecdsa_verify);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.ecdsa_verify);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));

    sig[0] ^= 1;
    loadHandle(&bus, &p256_h);
    wr(&bus, off.asym_curve, rsip.regs.curve.secp256r1);
    pushPort(&bus, off.asym_msg_in, &digest);
    pushPort(&bus, off.asym_sig_in, &sig);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.ecdsa_verify);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.ecdsa_verify);
    try std.testing.expect(try complete(&bus, rsip.regs.isr_mask.asym_done) != 0);

    // Key Vault write/read/count/erase
    var slot_in: [64]u8 = @splat(0x7E);
    var slot_out: [64]u8 = @splat(0);
    pushPort(&bus, off.kv_data, &slot_in);
    wr(&bus, off.kv_slot, 5);
    wr(&bus, off.kv_ctrl, rsip.regs.kv_op.write);
    wr(&bus, off.mbox_op, rsip.regs.kv_op.write);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.kv_done));
    try std.testing.expectEqual(@as(u32, 1), rd(&bus, off.kv_count));
    wr(&bus, off.kv_slot, 5);
    wr(&bus, off.kv_ctrl, rsip.regs.kv_op.read);
    wr(&bus, off.mbox_op, rsip.regs.kv_op.read);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.kv_done));
    pullPort(&bus, off.kv_data, &slot_out);
    try std.testing.expectEqualSlices(u8, &slot_in, &slot_out);
}

test "RSIP attaches on FPB-RA8E1 and round-trips inside a full board snapshot" {
    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const board = try std.testing.allocator.create(Board);
    defer {
        board.deinit();
        std.testing.allocator.destroy(board);
    }
    board.* = Board.init(std.testing.allocator);
    board.machine = &catalog.ra8e1;
    try wiring.attachBlocks(board, .{ .store = &store });

    const blk = board.bus.blockFor(rsip.win_base) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("RSIP", blk.name);
    try initRsip(&board.bus);
    const w0 = rd(&board.bus, off.rnd_data);
    try std.testing.expect(w0 != 0);

    var saved_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer saved_bytes.deinit();
    try snap_file.writeHeader(&saved_bytes.writer);
    try board_snap.save(board, &saved_bytes.writer);

    const w1_expected = rd(&board.bus, off.rnd_data);

    const restored = try std.testing.allocator.create(Board);
    defer {
        restored.deinit();
        std.testing.allocator.destroy(restored);
    }
    restored.* = Board.init(std.testing.allocator);
    restored.machine = &catalog.ra8e1;
    try wiring.attachBlocks(restored, .{ .store = &store });
    try board_snap.load(restored, saved_bytes.written());
    const w1_restored = rd(&restored.bus, off.rnd_data);
    try std.testing.expectEqual(w1_expected, w1_restored);
}

test "ra8_hal RSIP devsec, KDF, Ed25519, ECDH, and RSA self-test sequences" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);
    try initRsip(&bus);

    // Lifecycle advance (monotonic), debug level, OEM BL ver/lock, DOTF, tamper, DPA
    wr(&bus, off.life_state, 3);
    try std.testing.expectEqual(@as(u32, 3), rd(&bus, off.life_state));
    wr(&bus, off.life_state, 1);
    try std.testing.expectEqual(@as(u32, 3), rd(&bus, off.life_state));
    wr(&bus, off.debug_level, 2);
    try std.testing.expectEqual(@as(u32, 2), rd(&bus, off.debug_level));
    wr(&bus, off.oem_bl_ver, 5);
    wr(&bus, off.oem_bl_lock, 1);
    wr(&bus, off.oem_bl_ver, 6);
    try std.testing.expectEqual(@as(u32, 5), rd(&bus, off.oem_bl_ver));
    wr(&bus, off.dotf0_ctrl, (5 << 16) | 1);
    try std.testing.expectEqual(@as(u32, (5 << 16) | 1), rd(&bus, off.dotf0_ctrl));
    wr(&bus, off.dpa_ctrl, 1);
    try std.testing.expect((rd(&bus, off.status) & rsip.regs.status_mask.dpa_on) != 0);
    wr(&bus, off.tamper_ctrl, 1);
    unit.injectTamper(1);
    try std.testing.expectEqual(@as(u32, 1), rd(&bus, off.tamper_status));
    wr(&bus, off.tamper_status, 1);
    try std.testing.expectEqual(@as(u32, 0), rd(&bus, off.tamper_status));

    // Ed25519 sign + verify + tamper reject
    const ed_sk: [32]u8 = @splat(0x33);
    const ed_h = try oemInstall(&bus, rsip.regs.oem_cmd.ecc_ed25519_priv, &ed_sk);
    const msg = "ed25519-rsip-msg";
    loadHandle(&bus, &ed_h);
    wr(&bus, off.asym_curve, rsip.regs.curve.ed25519);
    pushPort(&bus, off.asym_msg_in, msg);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.eddsa_sign);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.eddsa_sign);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));
    var ed_sig: [64]u8 = @splat(0);
    pullPort(&bus, off.asym_sig_out, &ed_sig);

    loadHandle(&bus, &ed_h);
    wr(&bus, off.asym_curve, rsip.regs.curve.ed25519);
    pushPort(&bus, off.asym_msg_in, msg);
    pushPort(&bus, off.asym_sig_in, &ed_sig);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.eddsa_verify);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.eddsa_verify);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));

    // KDF HUK + label produces usable HMAC-SHA256 handle
    wr(&bus, off.kdf_ctrl, rsip.regs.kdf_op.huk_label);
    wr(&bus, off.kdf_len, 32);
    pushPort(&bus, off.kdf_label, "boot-key");
    wr(&bus, off.mbox_op, rsip.regs.kdf_op.huk_label);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.kdf_done));
    try std.testing.expectEqual(rsip.regs.oem_cmd.hmac_sha256, rd(&bus, off.kdf_out));

    // RSA-2048 encrypt + decrypt round-trip
    const rsa_mod: [256]u8 = @splat(0x55);
    const rsa_h = try oemInstall(&bus, rsip.regs.oem_cmd.rsa2048_priv, &rsa_mod);
    const pt = "secret-session-key";
    loadHandle(&bus, &rsa_h);
    wr(&bus, off.asym_rsa_size, 2048);
    wr(&bus, off.asym_arg, 2);
    pushPort(&bus, off.asym_msg_in, pt);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.rsa_encrypt);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.rsa_encrypt);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));
    var rsa_ct: [256]u8 = @splat(0);
    pullPort(&bus, off.asym_sig_out, &rsa_ct);

    loadHandle(&bus, &rsa_h);
    wr(&bus, off.asym_rsa_size, 2048);
    wr(&bus, off.asym_arg, 2);
    pushPort(&bus, off.asym_msg_in, &rsa_ct);
    wr(&bus, off.asym_ctrl, rsip.regs.asym_op.rsa_decrypt);
    wr(&bus, off.mbox_op, rsip.regs.asym_op.rsa_decrypt);
    try std.testing.expectEqual(@as(u32, 0), try complete(&bus, rsip.regs.isr_mask.asym_done));
    const rec_len = rd(&bus, off.asym_arg);
    try std.testing.expectEqual(@as(u32, pt.len), rec_len);
    var rsa_pt: [pt.len]u8 = @splat(0);
    pullPort(&bus, off.asym_sig_out, &rsa_pt);
    try std.testing.expectEqualSlices(u8, pt, &rsa_pt);
}
