//! Register offsets, bitmasks, and command encodings for the RSIP-E50D
//! behavioral model, matching `ra8-firmware/libs/hal/ra8_hal/src/regs/rsip*.zig`.
const std = @import("std");

/// RSIP-E50D aperture geometry (Secure base 0x403B_0000, NS alias 0x503B_0000).
/// Covers CTRL/MBOX (0x0000..0x01FF) through DATA/TRNG/SYM/HASH/ASYM/KV/KW/OEM/CMD
/// (0x1400..0x1BFF).
pub const win_base: u32 = 0x403B_0000;
pub const win_span: u32 = 0x2000;

/// Register offsets within the RSIP-E50D window.
pub const off = struct {
    pub const ctrl: u32 = 0x0000;
    pub const status: u32 = 0x0004;
    pub const ier: u32 = 0x0008;
    pub const isr: u32 = 0x000C;
    pub const bist: u32 = 0x0010;
    pub const tamper_ctrl: u32 = 0x0014;
    pub const tamper_status: u32 = 0x0018;
    pub const dpa_ctrl: u32 = 0x001C;
    pub const dotf0_ctrl: u32 = 0x0030;
    pub const dotf1_ctrl: u32 = 0x0034;
    pub const oem_bl_ver: u32 = 0x0050;
    pub const oem_bl_inc: u32 = 0x0054;
    pub const oem_bl_lock: u32 = 0x0058;
    pub const huk_ctrl: u32 = 0x0070;
    pub const uid_ctrl: u32 = 0x0074;
    pub const kdf_ctrl: u32 = 0x0090;
    pub const kdf_status: u32 = 0x0094;
    pub const kdf_label: u32 = 0x0098;
    pub const kdf_out: u32 = 0x009C;
    pub const kdf_info: u32 = 0x00A0;
    pub const kdf_salt: u32 = 0x00A4;
    pub const kdf_len: u32 = 0x00A8;
    pub const kdf_ikm: u32 = 0x00AC;
    pub const life_state: u32 = 0x00C0;
    pub const debug_level: u32 = 0x00C4;
    pub const mbox_op: u32 = 0x0100;
    pub const mbox_arg0: u32 = 0x0104;
    pub const mbox_arg1: u32 = 0x0108;
    pub const mbox_arg2: u32 = 0x010C;
    pub const mbox_arg3: u32 = 0x0110;
    pub const mbox_ret: u32 = 0x0140;
    pub const data_in0: u32 = 0x1400;
    pub const data_in1: u32 = 0x1404;
    pub const data_in2: u32 = 0x1408;
    pub const data_in3: u32 = 0x140C;
    pub const data_out0: u32 = 0x1410;
    pub const data_out1: u32 = 0x1414;
    pub const data_out2: u32 = 0x1418;
    pub const data_out3: u32 = 0x141C;
    pub const key_stage: u32 = 0x1420;
    pub const key_op_status: u32 = 0x1424;
    pub const rnd_ctrl: u32 = 0x1440;
    pub const rnd_status: u32 = 0x1444;
    pub const rnd_data: u32 = 0x1458;
    pub const sym_ctrl: u32 = 0x1500;
    pub const sym_status: u32 = 0x1504;
    pub const sym_keyh: u32 = 0x1508;
    pub const sym_iv0: u32 = 0x150C;
    pub const sym_iv1: u32 = 0x1510;
    pub const sym_iv2: u32 = 0x1514;
    pub const sym_iv3: u32 = 0x1518;
    pub const sym_aad_in: u32 = 0x151C;
    pub const sym_tag: u32 = 0x1520;
    pub const sym_aad_len: u32 = 0x1524;
    pub const sym_pt_len: u32 = 0x1528;
    pub const hash_ctrl: u32 = 0x1600;
    pub const hash_status: u32 = 0x1604;
    pub const hash_data_in: u32 = 0x1608;
    pub const hash_digest: u32 = 0x1610;
    pub const hash_hmac: u32 = 0x1660;
    pub const asym_ctrl: u32 = 0x1700;
    pub const asym_status: u32 = 0x1704;
    pub const asym_curve: u32 = 0x1708;
    pub const asym_arg: u32 = 0x170C;
    pub const asym_key: u32 = 0x1710;
    pub const asym_msg_in: u32 = 0x1714;
    pub const asym_sig_in: u32 = 0x1718;
    pub const asym_sig_out: u32 = 0x171C;
    pub const asym_pub_x: u32 = 0x1720;
    pub const asym_pub_y: u32 = 0x1724;
    pub const asym_shared: u32 = 0x1728;
    pub const asym_rsa_size: u32 = 0x172C;
    pub const kv_ctrl: u32 = 0x1800;
    pub const kv_slot: u32 = 0x1804;
    pub const kv_data: u32 = 0x1808;
    pub const kv_count: u32 = 0x180C;
    pub const kw_ctrl: u32 = 0x1900;
    pub const kw_kek: u32 = 0x1904;
    pub const kw_iv0: u32 = 0x1908;
    pub const kw_iv1: u32 = 0x190C;
    pub const kw_iv2: u32 = 0x1910;
    pub const kw_iv3: u32 = 0x1914;
    pub const kw_handle: u32 = 0x1918;
    pub const kw_blob_in: u32 = 0x191C;
    pub const kw_blob_out: u32 = 0x1920;
    pub const oem_ctrl: u32 = 0x1A00;
    pub const oem_arg: u32 = 0x1A04;
    pub const oem_iv: u32 = 0x1A08;
    pub const cmd_fifo: u32 = 0x1B00;
};

pub const ctrl_mask = struct {
    pub const enable: u32 = 0x0000_0001;
    pub const bist: u32 = 0x0000_0002;
    pub const reset: u32 = 0x0000_0004;
    pub const dpa_arm: u32 = 0x0000_0008;
    pub const irq_glob: u32 = 0x0000_0010;
};

pub const status_mask = struct {
    pub const ready: u32 = 0x0000_0001;
    pub const busy: u32 = 0x0000_0002;
    pub const bist_ok: u32 = 0x0000_0004;
    pub const kv_ok: u32 = 0x0000_0008;
    pub const huk_ok: u32 = 0x0000_0010;
    pub const dpa_on: u32 = 0x0000_0020;
    pub const err: u32 = 0x0000_0080;
};

pub const isr_mask = struct {
    pub const done: u32 = 0x0000_0001;
    pub const rnd: u32 = 0x0000_0002;
    pub const hash: u32 = 0x0000_0004;
    pub const asym_done: u32 = 0x0000_0008;
    pub const kv_done: u32 = 0x0000_0010;
    pub const kdf_done: u32 = 0x0000_0020;
    pub const err: u32 = 0x0000_0040;
    pub const tamper: u32 = 0x0000_0080;
    pub const all: u32 = 0x0000_00FF;
};

pub const tamper_src_all: u32 = 0x0007_003F;
pub const life_rma: u32 = 5;
pub const debug_al2: u32 = 2;
pub const kv_slot_count: usize = 16;
pub const kv_slot_bytes: usize = 64;

pub const oem_cmd = struct {
    pub const invalid: u32 = 0;
    pub const aes128: u32 = 5;
    pub const aes192: u32 = 6;
    pub const aes256: u32 = 7;
    pub const aes128_xts: u32 = 8;
    pub const aes256_xts: u32 = 9;
    pub const rsa2048_priv: u32 = 13;
    pub const rsa3072_priv: u32 = 15;
    pub const rsa4096_priv: u32 = 17;
    pub const ecc_secp256r1_priv: u32 = 23;
    pub const ecc_secp384r1_priv: u32 = 25;
    pub const hmac_sha224: u32 = 26;
    pub const hmac_sha256: u32 = 27;
    pub const ecc_brain256r1_priv: u32 = 29;
    pub const ecc_brain384r1_priv: u32 = 31;
    pub const ecc_brain512r1_priv: u32 = 33;
    pub const ecc_secp256k1_priv: u32 = 35;
    pub const ecc_secp521r1_priv: u32 = 37;
    pub const ecc_ed25519_priv: u32 = 39;
    pub const hmac_sha384: u32 = 40;
    pub const hmac_sha512: u32 = 41;
    pub const hmac_sha512_224: u32 = 42;
    pub const hmac_sha512_256: u32 = 43;
    pub const chacha20: u32 = 48;
};

pub const hash_alg = struct {
    pub const sha224: u32 = 0x01;
    pub const sha256: u32 = 0x02;
    pub const sha384: u32 = 0x03;
    pub const sha512: u32 = 0x04;
    pub const sha512_224: u32 = 0x05;
    pub const sha512_256: u32 = 0x06;
    pub const sha3_224: u32 = 0x11;
    pub const sha3_256: u32 = 0x12;
    pub const sha3_384: u32 = 0x13;
    pub const sha3_512: u32 = 0x14;
    pub const shake128: u32 = 0x18;
    pub const shake256: u32 = 0x19;
};

pub const sym_alg = struct {
    pub const aes128: u8 = 1;
    pub const aes192: u8 = 2;
    pub const aes256: u8 = 3;
    pub const chacha20: u8 = 4;
    pub const poly1305: u8 = 5;
};

pub const aes_mode = struct {
    pub const ecb: u8 = 0;
    pub const cbc: u8 = 1;
    pub const ctr: u8 = 2;
    pub const gcm: u8 = 3;
    pub const ccm: u8 = 4;
    pub const xts: u8 = 5;
    pub const cmac: u8 = 6;
    pub const gmac: u8 = 7;
};

pub const curve = struct {
    pub const secp192r1: u8 = 0;
    pub const secp224r1: u8 = 1;
    pub const secp256r1: u8 = 2;
    pub const secp384r1: u8 = 3;
    pub const secp521r1: u8 = 4;
    pub const brain256r1: u8 = 5;
    pub const brain384r1: u8 = 6;
    pub const brain512r1: u8 = 7;
    pub const ed25519: u8 = 8;
    pub const secp256k1: u8 = 9;
};

pub const asym_op = struct {
    pub const rsa_sign: u32 = 1;
    pub const rsa_verify: u32 = 2;
    pub const rsa_encrypt: u32 = 3;
    pub const rsa_decrypt: u32 = 4;
    pub const ecdsa_sign: u32 = 5;
    pub const ecdsa_verify: u32 = 6;
    pub const ecdh_compute: u32 = 7;
    pub const ecc_keygen: u32 = 8;
    pub const eddsa_sign: u32 = 9;
    pub const eddsa_verify: u32 = 10;
};

pub const kv_op = struct {
    pub const idle: u32 = 0;
    pub const read: u32 = 1;
    pub const write: u32 = 2;
    pub const erase: u32 = 3;
    pub const count: u32 = 4;
};

pub const kw_op = struct {
    pub const wrap: u32 = 1;
    pub const unwrap: u32 = 2;
};

pub const kdf_op = struct {
    pub const huk_label: u32 = 0x01;
    pub const uid_label: u32 = 0x02;
    pub const hkdf_sha256: u32 = 0x10;
    pub const hkdf_sha384: u32 = 0x11;
    pub const hkdf_sha512: u32 = 0x12;
};

pub const handle_words = struct {
    pub const max: usize = 260;
    pub const aes128: u32 = 8;
    pub const aes192: u32 = 12;
    pub const aes256: u32 = 12;
    pub const chacha20: u32 = 12;
    pub const hmac_sha224: u32 = 12;
    pub const hmac_sha256: u32 = 12;
    pub const hmac_sha384: u32 = 16;
    pub const hmac_sha512: u32 = 20;
    pub const ecc256_priv: u32 = 12;
    pub const ecc384_priv: u32 = 16;
    pub const ecc521_priv: u32 = 24;
    pub const rsa2048_priv: u32 = 132;
    pub const rsa3072_priv: u32 = 196;
    pub const rsa4096_priv: u32 = 260;
};

pub fn handleWordsFor(cmd: u32) u32 {
    return switch (cmd) {
        oem_cmd.aes128, oem_cmd.aes128_xts => handle_words.aes128,
        oem_cmd.aes192 => handle_words.aes192,
        oem_cmd.aes256, oem_cmd.aes256_xts => handle_words.aes256,
        oem_cmd.chacha20 => handle_words.chacha20,
        oem_cmd.hmac_sha224 => handle_words.hmac_sha224,
        oem_cmd.hmac_sha256 => handle_words.hmac_sha256,
        oem_cmd.hmac_sha384 => handle_words.hmac_sha384,
        oem_cmd.hmac_sha512, oem_cmd.hmac_sha512_224, oem_cmd.hmac_sha512_256 => handle_words.hmac_sha512,
        oem_cmd.ecc_secp256r1_priv,
        oem_cmd.ecc_secp256k1_priv,
        oem_cmd.ecc_brain256r1_priv,
        oem_cmd.ecc_ed25519_priv,
        => handle_words.ecc256_priv,
        oem_cmd.ecc_secp384r1_priv,
        oem_cmd.ecc_brain384r1_priv,
        oem_cmd.ecc_brain512r1_priv,
        => handle_words.ecc384_priv,
        oem_cmd.ecc_secp521r1_priv => handle_words.ecc521_priv,
        oem_cmd.rsa2048_priv => handle_words.rsa2048_priv,
        oem_cmd.rsa3072_priv => handle_words.rsa3072_priv,
        oem_cmd.rsa4096_priv => handle_words.rsa4096_priv,
        else => 0,
    };
}

pub fn aesAlgByte(cmd: u32) u8 {
    return switch (cmd) {
        oem_cmd.aes128 => sym_alg.aes128,
        oem_cmd.aes192 => sym_alg.aes192,
        oem_cmd.aes256 => sym_alg.aes256,
        else => 0,
    };
}

pub fn curveBytes(c: u8) u32 {
    return switch (c) {
        curve.secp192r1 => 24,
        curve.secp224r1 => 28,
        curve.secp256r1, curve.brain256r1, curve.ed25519, curve.secp256k1 => 32,
        curve.secp384r1, curve.brain384r1 => 48,
        curve.brain512r1 => 64,
        curve.secp521r1 => 66,
        else => 0,
    };
}

pub fn rsaModBytes(size: u32) u32 {
    return switch (size) {
        1024, 2048, 3072, 4096 => size / 8,
        else => 0,
    };
}

test "handleWordsFor and curveBytes match ra8_hal tables" {
    try std.testing.expectEqual(@as(u32, 8), handleWordsFor(oem_cmd.aes128));
    try std.testing.expectEqual(@as(u32, 12), handleWordsFor(oem_cmd.aes256));
    try std.testing.expectEqual(@as(u32, 12), handleWordsFor(oem_cmd.ecc_secp256r1_priv));
    try std.testing.expectEqual(@as(u32, 16), handleWordsFor(oem_cmd.ecc_secp384r1_priv));
    try std.testing.expectEqual(@as(u32, 132), handleWordsFor(oem_cmd.rsa2048_priv));
    try std.testing.expectEqual(@as(u32, 260), handleWordsFor(oem_cmd.rsa4096_priv));
    try std.testing.expectEqual(@as(u32, 0), handleWordsFor(oem_cmd.invalid));
    try std.testing.expectEqual(@as(u32, 32), curveBytes(curve.secp256r1));
    try std.testing.expectEqual(@as(u32, 48), curveBytes(curve.secp384r1));
    try std.testing.expectEqual(@as(u32, 66), curveBytes(curve.secp521r1));
    try std.testing.expectEqual(@as(u32, 256), rsaModBytes(2048));
}
