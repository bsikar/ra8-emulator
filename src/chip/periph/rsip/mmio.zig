//! Register read/write handlers for the RSIP-E50D MMIO aperture.
const std = @import("std");

const dispatch = @import("dispatch.zig");
const regs = @import("regs.zig");

pub fn readReg(self: anytype, off: u32) u32 {
    if (off < 0x0200) return readCtrlMbox(self, off);
    if (off < 0x1500) return readDataRnd(self, off);
    if (off < 0x1700) return readSymHash(self, off);
    return readAsymKvKw(self, off);
}

pub fn peekReg(self: anytype, off: u32) u32 {
    return switch (off) {
        regs.off.ctrl => self.ctrl,
        regs.off.status => self.computeStatus(),
        regs.off.ier => self.ier,
        regs.off.isr => self.isr,
        regs.off.bist => @intFromBool(self.bist_ok),
        regs.off.tamper_ctrl => self.tamper_ctrl,
        regs.off.tamper_status => self.tamper_status,
        regs.off.dpa_ctrl => self.dpa_ctrl,
        regs.off.dotf0_ctrl => self.dotf_ctrl[0],
        regs.off.dotf1_ctrl => self.dotf_ctrl[1],
        regs.off.oem_bl_ver => self.oem_bl_ver,
        regs.off.oem_bl_lock => self.oem_bl_lock,
        regs.off.life_state => self.life_state,
        regs.off.debug_level => self.debug_level,
        regs.off.mbox_ret => self.mbox_ret,
        regs.off.hash_status => self.hash_status,
        regs.off.kv_count => @popCount(self.kv_occupied),
        regs.off.kw_handle => self.kw_handle,
        else => 0,
    };
}

pub fn writeReg(self: anytype, off: u32, width: u3, value: u32) void {
    if (off < 0x0200) {
        writeCtrlMbox(self, off, width, value);
    } else if (off < 0x1500) {
        writeDataRnd(self, off, width, value);
    } else if (off < 0x1700) {
        writeSymHash(self, off, width, value);
    } else {
        writeAsymKvKwOem(self, off, width, value);
    }
}

fn readCtrlMbox(self: anytype, off: u32) u32 {
    return switch (off) {
        regs.off.ctrl => self.ctrl,
        regs.off.status => self.computeStatus(),
        regs.off.ier => self.ier,
        regs.off.isr => self.isr,
        regs.off.bist => @intFromBool(self.bist_ok),
        regs.off.tamper_ctrl => self.tamper_ctrl,
        regs.off.tamper_status => self.tamper_status,
        regs.off.dpa_ctrl => self.dpa_ctrl,
        regs.off.dotf0_ctrl => self.dotf_ctrl[0],
        regs.off.dotf1_ctrl => self.dotf_ctrl[1],
        regs.off.oem_bl_ver => self.oem_bl_ver,
        regs.off.oem_bl_inc => self.oem_bl_inc,
        regs.off.oem_bl_lock => self.oem_bl_lock,
        regs.off.huk_ctrl => self.huk_ctrl,
        regs.off.uid_ctrl => self.uid_ctrl,
        regs.off.kdf_ctrl => self.kdf_ctrl,
        regs.off.kdf_status => regs.isr_mask.done,
        regs.off.kdf_out => popWord(&self.kdf_out, self.kdf_out.len, &self.kdf_out_pos),
        regs.off.life_state => self.life_state,
        regs.off.debug_level => self.debug_level,
        regs.off.mbox_op => self.mbox_op,
        regs.off.mbox_arg0 => self.mbox_args[0],
        regs.off.mbox_arg1 => self.mbox_args[1],
        regs.off.mbox_arg2 => self.mbox_args[2],
        regs.off.mbox_arg3 => self.mbox_args[3],
        regs.off.mbox_ret => self.mbox_ret,
        else => 0,
    };
}

fn readDataRnd(self: anytype, off: u32) u32 {
    return switch (off) {
        regs.off.data_out0,
        regs.off.data_out1,
        regs.off.data_out2,
        regs.off.data_out3,
        => popBytesWord(&self.data_out, self.data_out_len, &self.data_out_pos),
        regs.off.key_stage => popWord(&self.key_stage_out, self.key_stage_out_len, &self.key_stage_read),
        regs.off.key_op_status => regs.status_mask.ready,
        regs.off.rnd_ctrl => self.drbg.ctrl,
        regs.off.rnd_status => if ((self.ctrl & regs.ctrl_mask.enable) != 0) @as(u32, 3) else 0,
        regs.off.rnd_data => blk: {
            self.ops_executed +%= 1;
            break :blk self.drbg.nextWord();
        },
        else => 0,
    };
}

fn readSymHash(self: anytype, off: u32) u32 {
    return switch (off) {
        regs.off.sym_ctrl => self.sym_ctrl,
        regs.off.sym_status => regs.status_mask.ready,
        regs.off.sym_keyh => self.sym_keyh,
        regs.off.sym_tag => popBytesWord(&self.sym_tag_out, 16, &self.sym_tag_out_pos),
        regs.off.hash_ctrl => self.hash_alg,
        regs.off.hash_status => self.hash_status,
        regs.off.hash_digest => blk: {
            if (!self.hash_finalized) dispatch.finalizeHash(self);
            break :blk popBytesWord(&self.hash_out, self.hash_out_len, &self.hash_digest_pos);
        },
        regs.off.hash_hmac => self.hash_hmac_alg,
        else => 0,
    };
}

fn readAsymKvKw(self: anytype, off: u32) u32 {
    return switch (off) {
        regs.off.asym_ctrl => self.asym_ctrl,
        regs.off.asym_status => regs.status_mask.ready,
        regs.off.asym_curve => self.asym_curve,
        regs.off.asym_arg => self.asym_arg,
        regs.off.asym_sig_out => popBytesWord(&self.asym_sig_out, self.asym_sig_out_len, &self.asym_sig_out_pos),
        regs.off.asym_pub_x => popBytesWord(&self.asym_pub_x, self.asym_pub_x_len, &self.asym_pub_x_pos),
        regs.off.asym_pub_y => popBytesWord(&self.asym_pub_y, self.asym_pub_y_len, &self.asym_pub_y_pos),
        regs.off.asym_shared => popWord(&self.asym_shared, self.asym_shared.len, &self.asym_shared_pos),
        regs.off.asym_rsa_size => self.asym_rsa_size,
        regs.off.kv_ctrl => self.kv_ctrl,
        regs.off.kv_slot => self.kv_slot,
        regs.off.kv_data => popBytesWord(&self.kv_buf, regs.kv_slot_bytes, &self.kv_pos),
        regs.off.kv_count => @popCount(self.kv_occupied),
        regs.off.kw_ctrl => self.kw_ctrl,
        regs.off.kw_kek => self.kw_kek,
        regs.off.kw_handle => self.kw_handle,
        regs.off.kw_blob_out => popWord(&self.kw_blob_out, self.kw_blob_out_len, &self.kw_blob_out_pos),
        else => 0,
    };
}

fn writeCtrlMbox(self: anytype, off: u32, width: u3, value: u32) void {
    switch (off) {
        regs.off.ctrl => writeCtrl(self, value),
        regs.off.ier => self.ier = value & regs.isr_mask.all,
        regs.off.isr => self.isr &= ~(value & regs.isr_mask.all),
        regs.off.tamper_ctrl => self.tamper_ctrl = value & regs.tamper_src_all,
        regs.off.tamper_status => self.tamper_status &= ~(value & regs.tamper_src_all),
        regs.off.dpa_ctrl => self.dpa_ctrl = value & 1,
        regs.off.dotf0_ctrl => self.dotf_ctrl[0] = value,
        regs.off.dotf1_ctrl => self.dotf_ctrl[1] = value,
        regs.off.oem_bl_ver => {
            if (self.oem_bl_lock == 0 and value >= self.oem_bl_ver) self.oem_bl_ver = value;
        },
        regs.off.oem_bl_inc => self.oem_bl_inc = value,
        regs.off.oem_bl_lock => if (value != 0) {
            self.oem_bl_lock = 1;
        },
        regs.off.huk_ctrl => self.huk_ctrl = value,
        regs.off.uid_ctrl => self.uid_ctrl = value,
        regs.off.kdf_ctrl => armKdf(self, value),
        regs.off.kdf_label, regs.off.kdf_info => pushBytes(&self.kdf_label, &self.kdf_label_len, width, value),
        regs.off.kdf_salt => pushBytes(&self.kdf_salt, &self.kdf_salt_len, width, value),
        regs.off.kdf_len => self.kdf_len = value,
        regs.off.kdf_ikm => {
            self.kdf_ikm_alg = value;
            self.key_stage_len = 0;
        },
        regs.off.life_state => {
            if (value <= regs.life_rma and value >= self.life_state) self.life_state = value;
        },
        regs.off.debug_level => if (value <= regs.debug_al2) {
            self.debug_level = value;
        },
        regs.off.mbox_op => dispatch.executeMailbox(self, value),
        regs.off.mbox_arg0 => self.mbox_args[0] = value,
        regs.off.mbox_arg1 => self.mbox_args[1] = value,
        regs.off.mbox_arg2 => self.mbox_args[2] = value,
        regs.off.mbox_arg3 => self.mbox_args[3] = value,
        else => {},
    }
}

fn writeCtrl(self: anytype, value: u32) void {
    if ((value & regs.ctrl_mask.reset) != 0) {
        self.softReset();
        return;
    }
    self.ctrl = value;
    if ((value & regs.ctrl_mask.bist) != 0 and (value & regs.ctrl_mask.enable) != 0) {
        self.bist_ok = true;
    }
}

fn armKdf(self: anytype, value: u32) void {
    self.kdf_ctrl = value;
    self.kdf_label_len = 0;
    self.kdf_salt_len = 0;
    self.kdf_out_pos = 0;
    self.kdf_ikm_alg = 0;
    self.armed_engine = .kdf;
}

fn writeDataRnd(self: anytype, off: u32, width: u3, value: u32) void {
    switch (off) {
        regs.off.data_in0,
        regs.off.data_in1,
        regs.off.data_in2,
        regs.off.data_in3,
        => pushBytes(&self.data_in, &self.data_in_len, width, value),
        regs.off.key_stage => pushWord(&self.key_stage, &self.key_stage_len, value),
        regs.off.rnd_ctrl => {
            self.drbg.ctrl = value;
            if ((value & 2) != 0) self.drbg.resetCounter();
            if ((value & 1) != 0) self.isr |= regs.isr_mask.rnd;
        },
        else => {},
    }
}

fn writeSymHash(self: anytype, off: u32, width: u3, value: u32) void {
    switch (off) {
        regs.off.sym_ctrl => armSym(self, value),
        regs.off.sym_keyh => stageSymKey(self, value),
        regs.off.sym_iv0 => std.mem.writeInt(u32, self.sym_iv[0..4], value, .little),
        regs.off.sym_iv1 => std.mem.writeInt(u32, self.sym_iv[4..8], value, .little),
        regs.off.sym_iv2 => std.mem.writeInt(u32, self.sym_iv[8..12], value, .little),
        regs.off.sym_iv3 => std.mem.writeInt(u32, self.sym_iv[12..16], value, .little),
        regs.off.sym_aad_in => pushBytes(&self.sym_aad_buf, &self.sym_aad_buf_len, width, value),
        regs.off.sym_tag => pushBytes(&self.sym_tag_in, &self.sym_tag_in_pos, width, value),
        regs.off.sym_aad_len => {
            self.sym_aad_len = value;
            self.sym_aad_len_set = true;
            self.sym_aad_buf_len = 0;
        },
        regs.off.sym_pt_len => {
            self.sym_pt_len = value;
            self.sym_pt_len_set = true;
        },
        regs.off.hash_ctrl => startHash(self, value),
        regs.off.hash_status => writeHashStatus(self, value),
        regs.off.hash_data_in => {
            pushBytes(&self.hash_buf, &self.hash_buf_len, width, value);
            self.hash_finalized = false;
        },
        regs.off.hash_hmac => self.hash_hmac_alg = value,
        else => {},
    }
}

fn armSym(self: anytype, value: u32) void {
    self.sym_ctrl = value;
    self.data_in_len = 0;
    self.data_out_len = 0;
    self.data_out_pos = 0;
    self.sym_tag_out_pos = 0;
    self.armed_engine = .sym;
}

fn stageSymKey(self: anytype, value: u32) void {
    self.sym_keyh = value;
    self.key_stage_len = 0;
    self.sym_aad_buf_len = 0;
    self.sym_aad_len_set = false;
    self.sym_pt_len_set = false;
    self.sym_tag_in_pos = 0;
    self.asym_msg_len = 0;
    self.asym_sig_in_len = 0;
    self.asym_pub_x_len = 0;
    self.asym_pub_y_len = 0;
}

fn startHash(self: anytype, value: u32) void {
    self.hash_alg = value;
    self.hash_buf_len = 0;
    self.hash_digest_pos = 0;
    self.hash_finalized = false;
    self.hash_status = regs.isr_mask.done;
}

fn writeHashStatus(self: anytype, value: u32) void {
    self.hash_status = value;
    if ((value & regs.isr_mask.done) == 0) {
        self.hash_hmac_alg = 0;
        self.key_stage_len = 0;
    }
}

fn writeAsymKvKwOem(self: anytype, off: u32, width: u3, value: u32) void {
    switch (off) {
        regs.off.asym_ctrl => {
            self.asym_ctrl = value;
            self.armed_engine = .asym;
        },
        regs.off.asym_curve => self.asym_curve = value,
        regs.off.asym_arg => self.asym_arg = value,
        regs.off.asym_rsa_size => self.asym_rsa_size = value,
        regs.off.asym_msg_in => pushBytes(&self.asym_msg, &self.asym_msg_len, width, value),
        regs.off.asym_sig_in => pushBytes(&self.asym_sig_in, &self.asym_sig_in_len, width, value),
        regs.off.asym_pub_x => pushBytes(&self.asym_pub_x, &self.asym_pub_x_len, width, value),
        regs.off.asym_pub_y => pushBytes(&self.asym_pub_y, &self.asym_pub_y_len, width, value),
        regs.off.kv_ctrl => {
            self.kv_ctrl = value;
            self.armed_engine = .kv;
        },
        regs.off.kv_slot => self.kv_slot = value,
        regs.off.kv_data => pushBytes(&self.kv_buf, &self.kv_pos, width, value),
        regs.off.kw_ctrl => {
            self.kw_ctrl = value;
            self.armed_engine = .kw;
        },
        regs.off.kw_kek => stageKwKek(self, value),
        regs.off.kw_iv0 => std.mem.writeInt(u32, self.kw_iv[0..4], value, .little),
        regs.off.kw_iv1 => std.mem.writeInt(u32, self.kw_iv[4..8], value, .little),
        regs.off.kw_iv2 => std.mem.writeInt(u32, self.kw_iv[8..12], value, .little),
        regs.off.kw_iv3 => std.mem.writeInt(u32, self.kw_iv[12..16], value, .little),
        regs.off.kw_handle => self.kw_handle = value,
        regs.off.kw_blob_in => pushWord(&self.kw_blob_in, &self.kw_blob_in_len, value),
        regs.off.oem_ctrl => armOem(self, value),
        regs.off.oem_arg => self.oem_arg = value,
        regs.off.oem_iv => pushBytes(&self.oem_iv, &self.oem_iv_pos, width, value),
        else => {},
    }
}

fn stageKwKek(self: anytype, value: u32) void {
    self.kw_kek = value;
    self.key_stage_len = 0;
    self.kw_blob_in_len = 0;
    self.kw_blob_out_len = 0;
    self.kw_blob_out_pos = 0;
}

fn armOem(self: anytype, value: u32) void {
    self.oem_ctrl = value;
    self.data_in_len = 0;
    self.oem_iv_pos = 0;
    self.key_stage_read = 0;
    self.armed_engine = .oem;
}

fn pushWord(buf: []u32, len: *usize, value: u32) void {
    if (len.* >= buf.len) return;
    buf[len.*] = value;
    len.* += 1;
}

fn popWord(buf: []const u32, len: usize, pos: *usize) u32 {
    if (pos.* >= len or pos.* >= buf.len) return 0;
    const out = buf[pos.*];
    pos.* += 1;
    return out;
}

fn pushBytes(buf: []u8, len: *usize, width: u3, value: u32) void {
    const count: usize = switch (width) {
        1 => 1,
        2 => 2,
        else => 4,
    };
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, value, .little);
    const take = @min(count, buf.len -| len.*);
    @memcpy(buf[len.* .. len.* + take], raw[0..take]);
    len.* += take;
}

fn popBytesWord(buf: []const u8, len: usize, pos: *usize) u32 {
    if (pos.* >= len or pos.* >= buf.len) return 0;
    var raw: [4]u8 = @splat(0);
    const avail = @min(len, buf.len) - pos.*;
    const take = @min(4, avail);
    @memcpy(raw[0..take], buf[pos.* .. pos.* + take]);
    pos.* += take;
    return std.mem.readInt(u32, &raw, .little);
}
