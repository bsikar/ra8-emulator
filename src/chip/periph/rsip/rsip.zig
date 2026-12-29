//! Deterministic behavioral RSIP-E50D peripheral model (0x403B_0000..0x403B_1FFF).
//!
//! Models the Renesas Secure IP command/mailbox interface consumed by
//! `ra8-firmware/libs/hal/ra8_hal/src/{hw_rsip,rsip*}.zig`:
//! - Lifecycle init, BIST, tamper, DPA, DOTF routing, OEM BL monotonic counter.
//! - Seeded deterministic DRBG/TRNG (`RND_CTRL`/`RND_STATUS`/`RND_DATA`).
//! - SHA-224/256/384/512, SHA3, SHAKE, and HMAC backed by Zig `std.crypto`.
//! - AES-128/192/256 (ECB/CBC/CTR/GCM/CMAC/GMAC), ChaCha20, Poly1305.
//! - ECDSA (P-256/P-384/secp256k1/P-521), Ed25519, ECDH, ECC keygen, and RSA.
//! - HUK-protected key handle sealing, AES-GCM key wrap/unwrap, KV slots, KDF.
//!
//! Preserves full access telemetry and explicit `strict = true` (`--rsip-strict`)
//! fault mode for tests asserting zero unmodeled crypto operations.
const std = @import("std");

pub const aes = @import("aes.zig");
pub const aes192 = @import("aes192.zig");
pub const asym = @import("asym.zig");
pub const dispatch = @import("dispatch.zig");
pub const drbg = @import("drbg.zig");
pub const hash = @import("hash.zig");
pub const keys = @import("keys.zig");
const mmio = @import("mmio.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
pub const snapshot = @import("snapshot.zig");

pub const win_base: u32 = regs.win_base;
pub const win_span: u32 = regs.win_span;
pub const max_tracked_offsets: usize = 16;

pub const TrackedOffset = struct {
    offset: u32 = 0,
    reads: u64 = 0,
    writes: u64 = 0,
    ns_reads: u64 = 0,
    ns_writes: u64 = 0,
    last_write_value: u32 = 0,
    last_width: u3 = 0,
};

pub const Engine = enum(u8) { none, oem, sym, kv, kw, kdf, asym };

const ResolvedAccess = struct {
    offset: u32,
    nonsecure: bool,
};

const data_buf_cap: usize = 2048;
const hash_buf_cap: usize = 2048;
const aad_buf_cap: usize = 256;

/// Behavioral RSIP-E50D state, telemetry, and optional strict-fault gate.
pub const Rsip = struct {
    /// When true, every read/write faults on `Bus.tryRead`/`Bus.tryWrite`
    /// after recording telemetry, blocking all RSIP crypto operations.
    strict: bool = false,
    /// Link to `Bus.nonsecure` populated by `attach(&bus)`. Not snapshotted.
    nonsecure_flag: ?*const bool = null,

    // Access telemetry (preserved for text/JSON reports and strict tests).
    reads: u64 = 0,
    writes: u64 = 0,
    ns_reads: u64 = 0,
    ns_writes: u64 = 0,
    faulted_reads: u64 = 0,
    faulted_writes: u64 = 0,
    ops_executed: u64 = 0,
    unmodelled_ops: u64 = 0,
    last_offset: ?u32 = null,
    last_width: u3 = 0,
    last_write_value: u32 = 0,
    last_access: ?periph.Access = null,
    last_nonsecure: bool = false,
    offsets: [max_tracked_offsets]TrackedOffset = @splat(.{}),
    offset_count: usize = 0,
    overflow_offsets: u64 = 0,

    // Control, lifecycle, device-security, and root secrets.
    ctrl: u32 = 0,
    ier: u32 = 0,
    isr: u32 = 0,
    bist_ok: bool = false,
    tamper_ctrl: u32 = 0,
    tamper_status: u32 = 0,
    dpa_ctrl: u32 = 0,
    dotf_ctrl: [2]u32 = .{ 0, 0 },
    oem_bl_ver: u32 = 0,
    oem_bl_inc: u32 = 0,
    oem_bl_lock: u32 = 0,
    huk_ctrl: u32 = 0,
    uid_ctrl: u32 = 0,
    life_state: u32 = 0,
    debug_level: u32 = 0,
    huk: [32]u8 = keys.default_huk,
    uid: [16]u8 = keys.default_uid,

    // Deterministic DRBG/TRNG.
    drbg: drbg.Drbg = drbg.Drbg.init(),

    // Mailbox & data FIFOs.
    mbox_op: u32 = 0,
    mbox_args: [4]u32 = @splat(0),
    mbox_ret: u32 = 0,
    armed_engine: Engine = .none,
    key_stage: [regs.handle_words.max]u32 = @splat(0),
    key_stage_len: usize = 0,
    key_stage_out: [regs.handle_words.max]u32 = @splat(0),
    key_stage_out_len: usize = 0,
    key_stage_read: usize = 0,
    data_in: [data_buf_cap]u8 = @splat(0),
    data_in_len: usize = 0,
    data_out: [data_buf_cap]u8 = @splat(0),
    data_out_len: usize = 0,
    data_out_pos: usize = 0,

    // Symmetric cipher / AEAD state.
    sym_ctrl: u32 = 0,
    sym_keyh: u32 = 0,
    sym_iv: [16]u8 = @splat(0),
    sym_aad_buf: [aad_buf_cap]u8 = @splat(0),
    sym_aad_buf_len: usize = 0,
    sym_aad_len: usize = 0,
    sym_aad_len_set: bool = false,
    sym_pt_len: usize = 0,
    sym_pt_len_set: bool = false,
    sym_tag_in: [16]u8 = @splat(0),
    sym_tag_in_pos: usize = 0,
    sym_tag_out: [16]u8 = @splat(0),
    sym_tag_out_pos: usize = 0,

    // Hash / HMAC state.
    hash_alg: u32 = 0,
    hash_status: u32 = 0,
    hash_hmac_alg: u32 = 0,
    hash_buf: [hash_buf_cap]u8 = @splat(0),
    hash_buf_len: usize = 0,
    hash_out: [128]u8 = @splat(0),
    hash_out_len: usize = 0,
    hash_digest_pos: usize = 0,
    hash_finalized: bool = false,

    // Asymmetric crypto state.
    asym_ctrl: u32 = 0,
    asym_curve: u32 = 0,
    asym_arg: u32 = 0,
    asym_rsa_size: u32 = 0,
    asym_msg: [512]u8 = @splat(0),
    asym_msg_len: usize = 0,
    asym_sig_in: [512]u8 = @splat(0),
    asym_sig_in_len: usize = 0,
    asym_sig_out: [512]u8 = @splat(0),
    asym_sig_out_len: usize = 0,
    asym_sig_out_pos: usize = 0,
    asym_pub_x: [72]u8 = @splat(0),
    asym_pub_x_len: usize = 0,
    asym_pub_x_pos: usize = 0,
    asym_pub_y: [72]u8 = @splat(0),
    asym_pub_y_len: usize = 0,
    asym_pub_y_pos: usize = 0,
    asym_shared: [12]u32 = @splat(0),
    asym_shared_pos: usize = 0,

    // Key Vault (16 x 64B slots).
    kv_slots: [regs.kv_slot_count][regs.kv_slot_bytes]u8 = @splat(@splat(0)),
    kv_occupied: u16 = 0,
    kv_slot: u32 = 0,
    kv_ctrl: u32 = 0,
    kv_buf: [regs.kv_slot_bytes]u8 = @splat(0),
    kv_pos: usize = 0,

    // Key Wrap / Unwrap state.
    kw_ctrl: u32 = 0,
    kw_kek: u32 = 0,
    kw_iv: [16]u8 = @splat(0),
    kw_handle: u32 = 0,
    kw_blob_in: [regs.handle_words.max]u32 = @splat(0),
    kw_blob_in_len: usize = 0,
    kw_blob_out: [regs.handle_words.max]u32 = @splat(0),
    kw_blob_out_len: usize = 0,
    kw_blob_out_pos: usize = 0,

    // KDF state.
    kdf_ctrl: u32 = 0,
    kdf_len: u32 = 0,
    kdf_ikm_alg: u32 = 0,
    kdf_label: [128]u8 = @splat(0),
    kdf_label_len: usize = 0,
    kdf_salt: [128]u8 = @splat(0),
    kdf_salt_len: usize = 0,
    kdf_out: [13]u32 = @splat(0),
    kdf_out_pos: usize = 0,

    // OEM key installation state.
    oem_ctrl: u32 = 0,
    oem_arg: u32 = 0,
    oem_iv: [16]u8 = @splat(0),
    oem_iv_pos: usize = 0,

    pub fn init() Rsip {
        return .{};
    }

    pub fn seedDrbg(self: *Rsip, seed: [32]u8) void {
        self.drbg.reseed(seed);
    }

    pub fn injectTamper(self: *Rsip, sources: u32) void {
        self.tamper_status |= sources & regs.tamper_src_all;
        if ((self.tamper_status & self.tamper_ctrl) != 0) self.isr |= regs.isr_mask.tamper;
    }

    pub fn quiet(self: *const Rsip) bool {
        return self.reads == 0 and self.writes == 0;
    }

    /// True if strict mode faulted an access or an unmodeled crypto op was requested.
    pub fn contractViolation(self: *const Rsip) bool {
        return self.faulted_reads != 0 or self.faulted_writes != 0 or self.unmodelled_ops != 0;
    }

    pub fn distinctOffsets(self: *const Rsip) u64 {
        return @as(u64, self.offset_count) + self.overflow_offsets;
    }

    pub fn trackedOffsets(self: *const Rsip) []const TrackedOffset {
        return self.offsets[0..self.offset_count];
    }

    pub fn attach(self: *Rsip, bus: *periph.Bus) periph.Error!void {
        self.nonsecure_flag = &bus.nonsecure;
        try bus.add(self.block());
    }

    pub fn read(self: *Rsip, address: u32, width: u3) u32 {
        const resolved = self.classifyAddress(address);
        if (resolved.offset >= win_span) return 0;
        self.reads += 1;
        if (resolved.nonsecure) self.ns_reads += 1;
        self.updateLast(resolved, width, .read, null);
        self.recordOffset(resolved, width, .read, null);
        if (self.strict) {
            self.faulted_reads += 1;
            return 0;
        }
        return mmio.readReg(self, resolved.offset);
    }

    pub fn write(self: *Rsip, address: u32, width: u3, value: u32) void {
        const resolved = self.classifyAddress(address);
        if (resolved.offset >= win_span) return;
        self.writes += 1;
        if (resolved.nonsecure) self.ns_writes += 1;
        self.updateLast(resolved, width, .write, value);
        self.recordOffset(resolved, width, .write, value);
        if (self.strict) {
            self.faulted_writes += 1;
            return;
        }
        mmio.writeReg(self, resolved.offset, width, value);
    }

    /// Side-effect-free debugger peek.
    pub fn peek(self: *const Rsip, address: u32, width: u3) u32 {
        _ = width;
        if (self.strict) return 0;
        const resolved = self.classifyAddress(address);
        if (resolved.offset >= win_span) return 0;
        return mmio.peekReg(self, resolved.offset);
    }

    pub fn block(self: *Rsip) periph.Block {
        return .{
            .name = "RSIP",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
            .faultFn = faultThunk,
            .unmodelled = false,
        };
    }

    pub fn computeStatus(self: *const Rsip) u32 {
        var st: u32 = 0;
        if ((self.ctrl & regs.ctrl_mask.enable) != 0) {
            st |= regs.status_mask.ready | regs.status_mask.kv_ok | regs.status_mask.huk_ok;
        }
        if (self.bist_ok) st |= regs.status_mask.bist_ok;
        if (self.dpa_ctrl != 0 or (self.ctrl & regs.ctrl_mask.dpa_arm) != 0) st |= regs.status_mask.dpa_on;
        if (self.mbox_ret != 0) st |= regs.status_mask.err;
        return st;
    }

    pub fn softReset(self: *Rsip) void {
        self.ctrl = 0;
        self.isr = 0;
        self.bist_ok = false;
        self.mbox_ret = 0;
        self.armed_engine = .none;
        self.key_stage_len = 0;
        self.key_stage_out_len = 0;
        self.key_stage_read = 0;
        self.data_in_len = 0;
        self.data_out_len = 0;
        self.data_out_pos = 0;
        self.hash_status = 0;
        self.hash_buf_len = 0;
        self.hash_finalized = false;
        self.hash_hmac_alg = 0;
    }

    fn classifyAddress(self: *const Rsip, address: u32) ResolvedAccess {
        const canonical = periph.canonicalize(address);
        const flag_ns = if (self.nonsecure_flag) |flag| flag.* else false;
        return .{
            .offset = canonical -% win_base,
            .nonsecure = flag_ns or (canonical != address),
        };
    }

    fn updateLast(self: *Rsip, resolved: ResolvedAccess, width: u3, access: periph.Access, value: ?u32) void {
        self.last_offset = resolved.offset;
        self.last_width = width;
        self.last_access = access;
        self.last_nonsecure = resolved.nonsecure;
        if (value) |v| self.last_write_value = v;
    }

    fn recordOffset(self: *Rsip, resolved: ResolvedAccess, width: u3, access: periph.Access, value: ?u32) void {
        if (self.findOffsetSlot(resolved.offset)) |idx| {
            applyOffset(&self.offsets[idx], resolved.nonsecure, width, access, value);
            return;
        }
        if (self.offset_count < max_tracked_offsets) {
            self.offsets[self.offset_count] = .{ .offset = resolved.offset };
            applyOffset(&self.offsets[self.offset_count], resolved.nonsecure, width, access, value);
            self.offset_count += 1;
            return;
        }
        self.overflow_offsets += 1;
    }

    fn findOffsetSlot(self: *const Rsip, offset: u32) ?usize {
        for (self.offsets[0..self.offset_count], 0..) |entry, idx| {
            if (entry.offset == offset) return idx;
        }
        return null;
    }
};

fn applyOffset(slot: *TrackedOffset, nonsecure: bool, width: u3, access: periph.Access, value: ?u32) void {
    slot.last_width = width;
    switch (access) {
        .read => {
            slot.reads += 1;
            if (nonsecure) slot.ns_reads += 1;
        },
        .write => {
            slot.writes += 1;
            if (nonsecure) slot.ns_writes += 1;
            if (value) |v| slot.last_write_value = v;
        },
    }
}

/// Recover the RSIP instance from a registered bus block.
pub fn fromBlock(blk: periph.Block) ?*const Rsip {
    if (blk.readFn != readThunk) return null;
    return @ptrCast(@alignCast(blk.context));
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Rsip = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Rsip = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Rsip = @ptrCast(@alignCast(context));
    return self.peek(address, width);
}

fn faultThunk(context: *anyopaque) bool {
    const self: *const Rsip = @ptrCast(@alignCast(context));
    return self.strict;
}

test "RSIP lifecycle init, BIST, DRBG, and strict fault mode" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = Rsip.init();
    try unit.attach(&bus);

    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.contractViolation());

    try std.testing.expect(bus.tryWrite(win_base + regs.off.ctrl, 4, regs.ctrl_mask.reset));
    try std.testing.expect(bus.tryWrite(win_base + regs.off.ctrl, 4, regs.ctrl_mask.enable));
    try std.testing.expect(
        bus.tryWrite(win_base + regs.off.ctrl, 4, regs.ctrl_mask.enable | regs.ctrl_mask.bist),
    );
    const st = bus.tryRead(win_base + regs.off.status, 4).?;
    try std.testing.expect((st & regs.status_mask.ready) != 0);
    try std.testing.expect((st & regs.status_mask.bist_ok) != 0);

    const r0 = bus.tryRead(win_base + regs.off.rnd_data, 4).?;
    const r1 = bus.tryRead(win_base + regs.off.rnd_data, 4).?;
    try std.testing.expect(r0 != 0 and r0 != r1);
    try std.testing.expect(!unit.contractViolation());

    unit.strict = true;
    try std.testing.expectEqual(@as(?u32, null), bus.tryRead(win_base + regs.off.status, 4));
    try std.testing.expect(!bus.tryWrite(win_base + periph.ns_offset + regs.off.ctrl, 4, 1));
    try std.testing.expect(unit.contractViolation());
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_reads);
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_writes);
    try std.testing.expectEqual(@as(?*const Rsip, &unit), fromBlock(bus.blockFor(win_base).?.*));
}

test {
    _ = aes;
    _ = aes192;
    _ = asym;
    _ = dispatch;
    _ = drbg;
    _ = hash;
    _ = keys;
    _ = mmio;
    _ = regs;
    _ = snapshot;
}
