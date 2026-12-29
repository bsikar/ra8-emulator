//! Asymmetric mailbox dispatch (ECDSA, Ed25519, ECDH, ECC keygen, RSA)
//! for the RSIP-E50D peripheral model.
const asym = @import("asym.zig");
const keys = @import("keys.zig");
const regs = @import("regs.zig");

pub fn execAsym(self: anytype) void {
    self.asym_sig_out_pos = 0;
    self.asym_shared_pos = 0;
    if (self.asym_ctrl == regs.asym_op.ecc_keygen) {
        execEccKeygen(self);
        return;
    }
    const key = keys.unsealHandle(self.huk, self.sym_keyh, self.key_stage[0..self.key_stage_len]) catch {
        failAsym(self);
        return;
    };
    const key_slice = key.bytes[0..key.len];
    switch (self.asym_ctrl) {
        regs.asym_op.ecdsa_sign => execEcdsaSign(self, key_slice),
        regs.asym_op.ecdsa_verify => execEcdsaVerify(self, key_slice),
        regs.asym_op.eddsa_sign => execEddsaSign(self, key_slice),
        regs.asym_op.eddsa_verify => execEddsaVerify(self, key_slice),
        regs.asym_op.ecdh_compute => execEcdh(self, key_slice),
        regs.asym_op.rsa_sign,
        regs.asym_op.rsa_verify,
        regs.asym_op.rsa_encrypt,
        regs.asym_op.rsa_decrypt,
        => execRsa(self, key_slice),
        else => {
            self.unmodelled_ops +%= 1;
            failAsym(self);
        },
    }
}

fn execEcdsaSign(self: anytype, key: []const u8) void {
    const cid: u8 = @truncate(self.asym_curve);
    const n = asym.ecdsaSign(cid, key, self.asym_msg[0..self.asym_msg_len], &self.asym_sig_out) catch {
        failAsym(self);
        return;
    };
    self.asym_sig_out_len = n;
    self.isr |= regs.isr_mask.asym_done;
}

fn execEcdsaVerify(self: anytype, key: []const u8) void {
    const cid: u8 = @truncate(self.asym_curve);
    asym.ecdsaVerify(
        cid,
        key,
        self.asym_msg[0..self.asym_msg_len],
        self.asym_sig_in[0..self.asym_sig_in_len],
    ) catch {
        failAsym(self);
        return;
    };
    self.isr |= regs.isr_mask.asym_done;
}

fn execEddsaSign(self: anytype, key: []const u8) void {
    var sig: [64]u8 = undefined;
    asym.eddsaSign(key, self.asym_msg[0..self.asym_msg_len], &sig) catch {
        failAsym(self);
        return;
    };
    @memcpy(self.asym_sig_out[0..64], &sig);
    self.asym_sig_out_len = 64;
    self.isr |= regs.isr_mask.asym_done;
}

fn execEddsaVerify(self: anytype, key: []const u8) void {
    if (self.asym_sig_in_len < 64) {
        failAsym(self);
        return;
    }
    asym.eddsaVerify(key, self.asym_msg[0..self.asym_msg_len], self.asym_sig_in[0..64]) catch {
        failAsym(self);
        return;
    };
    self.isr |= regs.isr_mask.asym_done;
}

fn execEcdh(self: anytype, key: []const u8) void {
    const cid: u8 = @truncate(self.asym_curve);
    var shared: [32]u8 = undefined;
    asym.ecdhCompute(
        cid,
        key,
        self.asym_pub_x[0..self.asym_pub_x_len],
        self.asym_pub_y[0..self.asym_pub_y_len],
        &shared,
    ) catch {
        failAsym(self);
        return;
    };
    _ = keys.sealHandle(self.huk, regs.oem_cmd.hmac_sha256, &shared, &self.asym_shared) catch {
        failAsym(self);
        return;
    };
    self.isr |= regs.isr_mask.asym_done;
}

fn execEccKeygen(self: anytype) void {
    const cid: u8 = @truncate(self.asym_curve);
    var priv: [66]u8 = @splat(0);
    const res = asym.eccKeygen(cid, &self.drbg, &priv, &self.asym_pub_x, &self.asym_pub_y) catch {
        failAsym(self);
        return;
    };
    self.asym_pub_x_len = res.coord_len;
    self.asym_pub_y_len = res.coord_len;
    self.asym_pub_x_pos = 0;
    self.asym_pub_y_pos = 0;
    const cmd = curveOemCmd(cid);
    const words = keys.sealHandle(self.huk, cmd, priv[0..res.priv_len], &self.key_stage_out) catch {
        failAsym(self);
        return;
    };
    self.key_stage_out_len = words;
    self.key_stage_read = 0;
    self.isr |= regs.isr_mask.asym_done;
}

fn curveOemCmd(cid: u8) u32 {
    return switch (cid) {
        regs.curve.secp256r1 => regs.oem_cmd.ecc_secp256r1_priv,
        regs.curve.secp384r1 => regs.oem_cmd.ecc_secp384r1_priv,
        regs.curve.secp256k1 => regs.oem_cmd.ecc_secp256k1_priv,
        regs.curve.ed25519 => regs.oem_cmd.ecc_ed25519_priv,
        else => regs.oem_cmd.invalid,
    };
}

fn execRsa(self: anytype, key: []const u8) void {
    const mbytes = regs.rsaModBytes(self.asym_rsa_size);
    const msg = self.asym_msg[0..self.asym_msg_len];
    switch (self.asym_ctrl) {
        regs.asym_op.rsa_sign => {
            self.asym_sig_out_len = asym.rsaSign(key, mbytes, msg, &self.asym_sig_out) catch {
                failAsym(self);
                return;
            };
        },
        regs.asym_op.rsa_verify => {
            asym.rsaVerify(key, mbytes, msg, self.asym_sig_in[0..self.asym_sig_in_len]) catch {
                failAsym(self);
                return;
            };
        },
        regs.asym_op.rsa_encrypt => {
            self.asym_sig_out_len = asym.rsaEncrypt(key, mbytes, self.asym_arg, msg, &self.asym_sig_out) catch {
                failAsym(self);
                return;
            };
        },
        regs.asym_op.rsa_decrypt => {
            const rec = asym.rsaDecrypt(key, mbytes, self.asym_arg, msg, &self.asym_sig_out) catch {
                failAsym(self);
                return;
            };
            self.asym_sig_out_len = rec;
            self.asym_arg = @intCast(rec);
        },
        else => {},
    }
    self.isr |= regs.isr_mask.asym_done;
}

fn failAsym(self: anytype) void {
    self.mbox_ret = 1;
    self.isr |= regs.isr_mask.asym_done | regs.isr_mask.err;
}
