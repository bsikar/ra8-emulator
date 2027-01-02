//! Mailbox and hash execution engines for the RSIP-E50D peripheral model.
const std = @import("std");

const aes = @import("aes.zig");
const dispatch_asym = @import("dispatch_asym.zig");
const hash = @import("hash.zig");
const keys = @import("keys.zig");
const regs = @import("regs.zig");

/// Execute the currently armed mailbox engine upon a write to `MBOX_OP`.
pub fn executeMailbox(self: anytype, op: u32) void {
    self.mbox_op = op;
    self.mbox_ret = 0;
    const engine = self.armed_engine;
    self.armed_engine = .none;
    switch (engine) {
        .oem => execOem(self),
        .sym => execSym(self),
        .kv => execKv(self),
        .kw => execKw(self),
        .kdf => execKdf(self),
        .asym => dispatch_asym.execAsym(self),
        .none => {
            self.unmodelled_ops +%= 1;
            self.mbox_ret = 1;
            self.isr |= regs.isr_mask.done | regs.isr_mask.err;
            return;
        },
    }
    self.key_stage_len = 0;
    self.ops_executed +%= 1;
}

/// Finalize the staged hash or HMAC input into `self.hash_out` on first digest read.
pub fn finalizeHash(self: anytype) void {
    @memset(&self.hash_out, 0);
    const msg = self.hash_buf[0..self.hash_buf_len];
    if (self.hash_hmac_alg != 0) {
        finalizeHmac(self, msg);
    } else {
        const len = hash.computeHash(self.hash_alg, msg, &self.hash_out) orelse {
            self.unmodelled_ops +%= 1;
            self.hash_out_len = 0;
            self.hash_finalized = true;
            return;
        };
        self.hash_out_len = len;
    }
    self.hash_digest_pos = 0;
    self.hash_finalized = true;
    self.isr |= regs.isr_mask.hash;
    self.ops_executed +%= 1;
}

fn finalizeHmac(self: anytype, msg: []const u8) void {
    const key = keys.unsealHandle(self.huk, self.hash_hmac_alg, self.key_stage[0..self.key_stage_len]) catch {
        self.hash_out_len = 0;
        self.isr |= regs.isr_mask.err;
        return;
    };
    const len = hash.computeHmac(self.hash_hmac_alg, key.bytes[0..key.len], msg, &self.hash_out) orelse {
        self.unmodelled_ops +%= 1;
        self.hash_out_len = 0;
        return;
    };
    self.hash_out_len = len;
}

fn execOem(self: anytype) void {
    const src_len = @min(self.oem_arg, self.data_in_len);
    const words = keys.sealHandle(self.huk, self.oem_ctrl, self.data_in[0..src_len], &self.key_stage_out) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.key_stage_out_len = words;
    self.key_stage_read = 0;
    self.isr |= regs.isr_mask.done;
}

fn execSym(self: anytype) void {
    const alg_byte: u8 = @truncate(self.sym_ctrl & 0xFF);
    const mode: u8 = @truncate((self.sym_ctrl >> 8) & 0xFF);
    const decrypt = ((self.sym_ctrl >> 16) & 0xFF) != 0;
    const in_len: usize = if (self.sym_pt_len_set) @min(self.sym_pt_len, self.data_in_len) else self.data_in_len;
    const aad_len: usize = if (self.sym_aad_len_set) @min(self.sym_aad_len, self.sym_aad_buf_len) else 0;
    self.sym_pt_len_set = false;
    self.sym_aad_len_set = false;
    self.data_out_pos = 0;
    self.sym_tag_out_pos = 0;

    if (alg_byte == regs.sym_alg.poly1305) {
        execPoly1305(self, in_len);
        return;
    }
    if (alg_byte == regs.sym_alg.chacha20) {
        execChaCha(self, mode, decrypt, in_len, aad_len);
        return;
    }
    execAes(self, alg_byte, mode, decrypt, in_len, aad_len);
}

fn execPoly1305(self: anytype, in_len: usize) void {
    var otk: [32]u8 = @splat(0);
    const n_words = @min(self.key_stage_len, 8);
    for (0..n_words) |w| {
        std.mem.writeInt(u32, otk[w * 4 ..][0..4], self.key_stage[w], .little);
    }
    aes.runPoly1305(otk, self.data_in[0..in_len], &self.sym_tag_out);
    self.data_out_len = 0;
    self.isr |= regs.isr_mask.done;
}

fn execChaCha(self: anytype, mode: u8, decrypt: bool, in_len: usize, aad_len: usize) void {
    const unsealed = keys.unsealHandle(self.huk, self.sym_keyh, self.key_stage[0..self.key_stage_len]) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    if (unsealed.len < 32) {
        failMbox(self, regs.isr_mask.done);
        return;
    }
    const key32 = unsealed.bytes[0..32].*;
    const out_len = if (mode == regs.aes_mode.gcm)
        aes.runChaCha20Poly1305(
            key32,
            decrypt,
            self.sym_iv[0..12].*,
            self.sym_aad_buf[0..aad_len],
            self.data_in[0..in_len],
            &self.data_out,
            self.sym_tag_in,
            &self.sym_tag_out,
        )
    else
        aes.runChaCha20(
            key32,
            std.mem.readInt(u32, self.sym_iv[0..4], .little),
            self.sym_iv[4..16].*,
            self.data_in[0..in_len],
            &self.data_out,
        );
    self.data_out_len = out_len catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.isr |= regs.isr_mask.done;
}

fn execAes(self: anytype, alg_byte: u8, mode: u8, decrypt: bool, in_len: usize, aad_len: usize) void {
    const unsealed = keys.unsealHandle(self.huk, self.sym_keyh, self.key_stage[0..self.key_stage_len]) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    const key = aes.Key.fromAlgBytes(alg_byte, unsealed.bytes[0..unsealed.len]) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    const res = if (mode == regs.aes_mode.gcm or mode == regs.aes_mode.gmac) blk: {
        const pt = if (mode == regs.aes_mode.gmac) self.data_in[0..0] else self.data_in[0..in_len];
        break :blk aes.runAesGcm(
            key,
            decrypt,
            self.sym_iv[0..12].*,
            self.sym_aad_buf[0..aad_len],
            pt,
            &self.data_out,
            self.sym_tag_in,
            &self.sym_tag_out,
        );
    } else aes.runAesCipher(key, mode, decrypt, self.sym_iv, self.data_in[0..in_len], &self.data_out);

    self.data_out_len = res catch |err| {
        if (err == error.Unsupported) self.unmodelled_ops +%= 1;
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.isr |= regs.isr_mask.done;
}

fn execKv(self: anytype) void {
    const slot = self.kv_slot;
    if (slot >= regs.kv_slot_count) {
        failMbox(self, regs.isr_mask.kv_done);
        return;
    }
    const bit: u16 = @as(u16, 1) << @intCast(slot);
    switch (self.kv_ctrl) {
        regs.kv_op.read => {
            self.kv_buf = self.kv_slots[slot];
            self.kv_pos = 0;
        },
        regs.kv_op.write => {
            self.kv_slots[slot] = self.kv_buf;
            self.kv_occupied |= bit;
            self.kv_pos = 0;
        },
        regs.kv_op.erase => {
            @memset(&self.kv_slots[slot], 0);
            self.kv_occupied &= ~bit;
            self.kv_pos = 0;
        },
        else => {
            failMbox(self, regs.isr_mask.kv_done);
            return;
        },
    }
    self.isr |= regs.isr_mask.kv_done;
}

fn execKw(self: anytype) void {
    const kek_unsealed = keys.unsealHandle(self.huk, self.kw_kek, self.key_stage[0..self.key_stage_len]) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    const kek = aes.Key.fromAlgBytes(
        regs.aesAlgByte(self.kw_kek),
        kek_unsealed.bytes[0..kek_unsealed.len],
    ) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.kw_blob_out_pos = 0;
    if (self.kw_ctrl == regs.kw_op.wrap) {
        execKwWrap(self, kek);
    } else if (self.kw_ctrl == regs.kw_op.unwrap) {
        execKwUnwrap(self, kek);
    } else {
        failMbox(self, regs.isr_mask.done);
    }
}

fn execKwWrap(self: anytype, kek: aes.Key) void {
    const src = keys.unsealHandle(self.huk, self.kw_handle, self.kw_blob_in[0..self.kw_blob_in_len]) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    var blob: [keys.wrapped_blob_bytes]u8 = undefined;
    keys.wrapBlob(kek, self.kw_iv, self.kw_handle, src.bytes[0..src.len], &blob) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    for (0..16) |w| {
        self.kw_blob_out[w] = std.mem.readInt(u32, blob[w * 4 ..][0..4], .little);
    }
    self.kw_blob_out_len = 16;
    self.isr |= regs.isr_mask.done;
}

fn execKwUnwrap(self: anytype, kek: aes.Key) void {
    if (self.kw_blob_in_len < 16) {
        failMbox(self, regs.isr_mask.done);
        return;
    }
    var blob: [keys.wrapped_blob_bytes]u8 = undefined;
    for (0..16) |w| {
        std.mem.writeInt(u32, blob[w * 4 ..][0..4], self.kw_blob_in[w], .little);
    }
    const dec = keys.unwrapBlob(kek, self.kw_iv, &blob) catch {
        self.kw_handle = 0;
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.kw_handle = dec.alg;
    const words = keys.sealHandle(self.huk, dec.alg, dec.raw[0..dec.len], &self.kw_blob_out) catch {
        failMbox(self, regs.isr_mask.done);
        return;
    };
    self.kw_blob_out_len = words;
    self.isr |= regs.isr_mask.done;
}

fn execKdf(self: anytype) void {
    var ikm_buf: keys.Unsealed = .{};
    if (self.kdf_ikm_alg != 0) {
        ikm_buf = keys.unsealHandle(self.huk, self.kdf_ikm_alg, self.key_stage[0..self.key_stage_len]) catch {
            failMbox(self, regs.isr_mask.kdf_done);
            return;
        };
    }
    const derived_len = @min(@max(self.kdf_len, 1), 32);
    var derived: [32]u8 = @splat(0);
    keys.deriveKdf(
        self.kdf_ctrl,
        self.huk,
        self.uid,
        ikm_buf.bytes[0..ikm_buf.len],
        self.kdf_salt[0..self.kdf_salt_len],
        self.kdf_label[0..self.kdf_label_len],
        derived[0..derived_len],
    ) catch {
        failMbox(self, regs.isr_mask.kdf_done);
        return;
    };
    self.kdf_out[0] = regs.oem_cmd.hmac_sha256;
    _ = keys.sealHandle(self.huk, regs.oem_cmd.hmac_sha256, derived[0..derived_len], self.kdf_out[1..]) catch {
        failMbox(self, regs.isr_mask.kdf_done);
        return;
    };
    self.kdf_out_pos = 0;
    self.isr |= regs.isr_mask.kdf_done;
}

fn failMbox(self: anytype, done_mask: u32) void {
    self.mbox_ret = 1;
    self.isr |= done_mask | regs.isr_mask.err;
}
