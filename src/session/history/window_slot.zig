//! Complete architectural register state capture and slot representation (Section 4).
//!
//! Captures the Armv8-M CPU's complete architectural core state:
//! - Core register file (r0-r12, msp, psp, lr, pc, xpsr, control, primask,
//!   basepri, faultmask, msplim, psplim, low marks, pac keys, returns)
//! - Floating-point state (s0-s31, fpscr, vpr, fpccr, fpcar, fpdscr, cpacr)
//! - Banked security state (current mode, other msp/psp/limits/masks/control)
//! - Architectural slot counters (slots, retired, sync entries)
//! - Exclusive monitor and event register
//!
//! Stores compact deltas per slot (only modified fields), with symmetric
//! in-place swap enabling exact undo and redo.
const register_tag = @import("register_tag.zig");
const std = @import("std");

const banked_mod = @import("ra8_chip").core.banked;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const fp_state = @import("ra8_chip").core.cpu.fpu.state;
const position_mod = @import("ra8_chip").core.scheduler.position;
const regs_mod = @import("ra8_chip").core.cpu.regs;
const trail_mod = @import("trail.zig");

pub const Position = position_mod.Position;
pub const Core = trail_mod.Core;

pub const SlotKind = enum(u8) {
    ram_cpu = 0,
    complex = 1,
    board_tick = 2,
    barrier = 3,
};

pub const RegTag = register_tag.RegTag;
pub const reg_tag_count = register_tag.reg_tag_count;

pub const RegDiff = struct {
    tag: RegTag,
    pre_valid: bool = true,
    post_valid: bool = true,
    pre: u32 = 0,
    post: u32 = 0,

    pub fn swap(self: *RegDiff) void {
        std.mem.swap(u32, &self.pre, &self.post);
        std.mem.swap(bool, &self.pre_valid, &self.post_valid);
    }
};

pub const ArchState = struct {
    regs: regs_mod.Regs = .{},
    fp: fp_state.State = .{},
    banked: banked_mod.Banked = .{},
    slots: u64 = 0,
    retired: u64 = 0,
    sync_entries: u64 = 0,
    exclusive: ?u32 = null,
    event: bool = false,

    pub fn capture(cpu: *const cpu_mod.Cpu) ArchState {
        return .{
            .regs = cpu.regs,
            .fp = cpu.fp,
            .banked = cpu.banked,
            .slots = cpu.slots,
            .retired = cpu.retired,
            .sync_entries = cpu.sync_entries,
            .exclusive = cpu.exclusive,
            .event = cpu.event,
        };
    }

    pub fn restore(self: ArchState, cpu: *cpu_mod.Cpu) void {
        cpu.regs = self.regs;
        cpu.fp = self.fp;
        cpu.banked = self.banked;
        cpu.slots = self.slots;
        cpu.retired = self.retired;
        cpu.sync_entries = self.sync_entries;
        cpu.exclusive = self.exclusive;
        cpu.event = self.event;
    }

    pub fn readField(self: *const ArchState, tag: RegTag, val: *u32, valid: *bool) void {
        val.* = 0;
        valid.* = true;
        if (fpIndex(tag)) |index| {
            val.* = self.fp.bank.s[index];
            return;
        }
        switch (tag) {
            .r0, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12 => {
                val.* = self.regs.low[@backingInt(tag) - @backingInt(RegTag.r0)];
            },
            .msp => val.* = self.regs.msp,
            .psp => val.* = self.regs.psp,
            .lr => val.* = self.regs.lr,
            .pc => val.* = self.regs.pc,
            .xpsr => val.* = self.regs.xpsr,
            .control => val.* = self.regs.control,
            .primask => val.* = self.regs.primask,
            .basepri => val.* = self.regs.basepri,
            .faultmask => val.* = self.regs.faultmask,
            .msplim => val.* = self.regs.msplim,
            .psplim => val.* = self.regs.psplim,
            .low_msp => val.* = self.regs.low_msp,
            .low_psp => val.* = self.regs.low_psp,
            .pac_key_p0 => val.* = self.regs.pac_key_p[0],
            .pac_key_p1 => val.* = self.regs.pac_key_p[1],
            .pac_key_p2 => val.* = self.regs.pac_key_p[2],
            .pac_key_p3 => val.* = self.regs.pac_key_p[3],
            .pac_key_u0 => val.* = self.regs.pac_key_u[0],
            .pac_key_u1 => val.* = self.regs.pac_key_u[1],
            .pac_key_u2 => val.* = self.regs.pac_key_u[2],
            .pac_key_u3 => val.* = self.regs.pac_key_u[3],
            .exc_return => if (self.regs.exc_return) |v| {
                val.* = v;
            } else {
                valid.* = false;
            },
            .fnc_return => if (self.regs.fnc_return) |v| {
                val.* = v;
            } else {
                valid.* = false;
            },
            .fpscr => val.* = @bitCast(self.fp.fpscr),
            .vpr => val.* = @bitCast(self.fp.vpr),
            .fpccr => val.* = @bitCast(self.fp.context.fpccr),
            .fpcar => val.* = self.fp.context.fpcar,
            .fpdscr => val.* = self.fp.context.fpdscr,
            .cpacr => val.* = self.fp.cpacr,
            .banked_current => val.* = @backingInt(self.banked.current),
            .banked_other_msp => val.* = self.banked.other.msp,
            .banked_other_psp => val.* = self.banked.other.psp,
            .banked_other_msplim => val.* = self.banked.other.msplim,
            .banked_other_psplim => val.* = self.banked.other.psplim,
            .banked_other_primask => val.* = self.banked.other.primask,
            .banked_other_basepri => val.* = self.banked.other.basepri,
            .banked_other_faultmask => val.* = self.banked.other.faultmask,
            .banked_other_control => val.* = self.banked.other.control,
            .banked_other_low_msp => val.* = self.banked.other.low_msp,
            .banked_other_low_psp => val.* = self.banked.other.low_psp,
            .slots_lo => val.* = @truncate(self.slots),
            .slots_hi => val.* = @truncate(self.slots >> 32),
            .retired_lo => val.* = @truncate(self.retired),
            .retired_hi => val.* = @truncate(self.retired >> 32),
            .sync_entries_lo => val.* = @truncate(self.sync_entries),
            .sync_entries_hi => val.* = @truncate(self.sync_entries >> 32),
            .exclusive => if (self.exclusive) |v| {
                val.* = v;
            } else {
                valid.* = false;
            },
            .event => val.* = @intFromBool(self.event),
            else => unreachable, // S0-S31 were handled above.
        }
    }

    pub fn writeField(self: *ArchState, tag: RegTag, val: u32, valid: bool) void {
        if (fpIndex(tag)) |index| {
            self.fp.bank.s[index] = val;
            return;
        }
        switch (tag) {
            .r0, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12 => {
                self.regs.low[@backingInt(tag) - @backingInt(RegTag.r0)] = val;
            },
            .msp => self.regs.msp = val,
            .psp => self.regs.psp = val,
            .lr => self.regs.lr = val,
            .pc => self.regs.pc = val,
            .xpsr => self.regs.xpsr = val,
            .control => self.regs.control = val,
            .primask => self.regs.primask = val,
            .basepri => self.regs.basepri = val,
            .faultmask => self.regs.faultmask = val,
            .msplim => self.regs.msplim = val,
            .psplim => self.regs.psplim = val,
            .low_msp => self.regs.low_msp = val,
            .low_psp => self.regs.low_psp = val,
            .pac_key_p0 => self.regs.pac_key_p[0] = val,
            .pac_key_p1 => self.regs.pac_key_p[1] = val,
            .pac_key_p2 => self.regs.pac_key_p[2] = val,
            .pac_key_p3 => self.regs.pac_key_p[3] = val,
            .pac_key_u0 => self.regs.pac_key_u[0] = val,
            .pac_key_u1 => self.regs.pac_key_u[1] = val,
            .pac_key_u2 => self.regs.pac_key_u[2] = val,
            .pac_key_u3 => self.regs.pac_key_u[3] = val,
            .exc_return => self.regs.exc_return = if (valid) val else null,
            .fnc_return => self.regs.fnc_return = if (valid) val else null,
            .fpscr => self.fp.fpscr = @bitCast(val),
            .vpr => self.fp.vpr = @bitCast(val),
            .fpccr => self.fp.context.fpccr = @bitCast(val),
            .fpcar => self.fp.context.fpcar = val,
            .fpdscr => self.fp.context.fpdscr = val,
            .cpacr => self.fp.cpacr = val,
            .banked_current => self.banked.current = @fromBackingInt(@intCast(@as(u1, @truncate(val)))),
            .banked_other_msp => self.banked.other.msp = val,
            .banked_other_psp => self.banked.other.psp = val,
            .banked_other_msplim => self.banked.other.msplim = val,
            .banked_other_psplim => self.banked.other.psplim = val,
            .banked_other_primask => self.banked.other.primask = val,
            .banked_other_basepri => self.banked.other.basepri = val,
            .banked_other_faultmask => self.banked.other.faultmask = val,
            .banked_other_control => self.banked.other.control = val,
            .banked_other_low_msp => self.banked.other.low_msp = val,
            .banked_other_low_psp => self.banked.other.low_psp = val,
            .slots_lo => self.slots = (self.slots & 0xFFFF_FFFF_0000_0000) | val,
            .slots_hi => self.slots = (self.slots & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32),
            .retired_lo => self.retired = (self.retired & 0xFFFF_FFFF_0000_0000) | val,
            .retired_hi => self.retired = (self.retired & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32),
            .sync_entries_lo => self.sync_entries = (self.sync_entries & 0xFFFF_FFFF_0000_0000) | val,
            .sync_entries_hi => self.sync_entries = (self.sync_entries & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32),
            .exclusive => self.exclusive = if (valid) val else null,
            .event => self.event = (val != 0),
            else => unreachable, // S0-S31 were handled above.
        }
    }
};

/// Computes the minimal diff between two architectural register states.
pub fn diffArch(pre: *const ArchState, post: *const ArchState, out: []RegDiff) usize {
    var count: usize = 0;
    inline for (@typeInfo(RegTag).@"enum".field_values) |value| {
        const tag: RegTag = @fromBackingInt(@intCast(value));
        var pre_val: u32 = 0;
        var pre_valid: bool = true;
        pre.readField(tag, &pre_val, &pre_valid);
        var post_val: u32 = 0;
        var post_valid: bool = true;
        post.readField(tag, &post_val, &post_valid);
        if (pre_val != post_val or pre_valid != post_valid) {
            if (count < out.len) {
                out[count] = .{
                    .tag = tag,
                    .pre = pre_val,
                    .post = post_val,
                    .pre_valid = pre_valid,
                    .post_valid = post_valid,
                };
            }
            count += 1;
        }
    }
    return count;
}

/// Applies pre-state to `state` and swaps pre/post in `diffs` in place.
pub fn swapDiffInState(diffs: []RegDiff, state: *ArchState) void {
    var i = diffs.len;
    while (i > 0) {
        i -= 1;
        state.writeField(diffs[i].tag, diffs[i].pre, diffs[i].pre_valid);
        diffs[i].swap();
    }
}

pub const WindowSlot = struct {
    position: Position,
    kind: SlotKind,
    core: Core,
    diff_count: u16 = 0,
    byte_count: u32 = 0,
    honest_bytes: usize = 0,
    post_digest: [16]u8 = @splat(0),
};

fn fpIndex(tag: RegTag) ?usize {
    const value = @backingInt(tag);
    if (value < @backingInt(RegTag.s0) or value > @backingInt(RegTag.s31)) return null;
    return value - @backingInt(RegTag.s0);
}

const test_self = @This();

const testing = std.testing;
const slot_mod = test_self;
const test_ArchState = slot_mod.ArchState;
const test_RegTag = slot_mod.RegTag;
const test_RegDiff = slot_mod.RegDiff;

test "window slot: perturb every single field of ArchState and roundtrip" {
    var pre: test_ArchState = .{};
    var post: test_ArchState = .{};

    // Perturb every tag with distinct values
    inline for (@typeInfo(test_RegTag).@"enum".field_values) |value| {
        const tag: test_RegTag = @fromBackingInt(@intCast(value));
        const idx: u32 = value;
        const val_pre: u32 = 0x1000_0000 + idx * 0x101;
        const val_post: u32 = 0x2000_0000 + idx * 0x303;

        // Ensure both boolean/enum and u32 fields get valid distinct values
        switch (tag) {
            .banked_current => {
                pre.writeField(tag, 0, true);
                post.writeField(tag, 1, true);
            },
            .event => {
                pre.writeField(tag, 0, true);
                post.writeField(tag, 1, true);
            },
            .exc_return => {
                pre.writeField(tag, val_pre, false); // pre is null
                post.writeField(tag, val_post, true); // post is some
            },
            .fnc_return => {
                pre.writeField(tag, val_pre, true);
                post.writeField(tag, val_post, false);
            },
            .exclusive => {
                pre.writeField(tag, val_pre, true);
                post.writeField(tag, val_post, false);
            },
            else => {
                pre.writeField(tag, val_pre, true);
                post.writeField(tag, val_post, true);
            },
        }
    }

    var diff_buf: [slot_mod.reg_tag_count]test_RegDiff = undefined;
    const diff_count = slot_mod.diffArch(&pre, &post, &diff_buf);

    // Every field was perturbed, so diff_count must be equal to reg_tag_count
    try testing.expectEqual(slot_mod.reg_tag_count, diff_count);

    // Current state starts at post
    var current = post;

    // Undo: swaps in-place, state becomes pre
    slot_mod.swapDiffInState(diff_buf[0..diff_count], &current);

    inline for (@typeInfo(test_RegTag).@"enum".field_values) |value| {
        const tag: test_RegTag = @fromBackingInt(@intCast(value));
        var cur_v: u32 = 0;
        var cur_ok: bool = false;
        current.readField(tag, &cur_v, &cur_ok);

        var pre_v: u32 = 0;
        var pre_ok: bool = false;
        pre.readField(tag, &pre_v, &pre_ok);

        try testing.expectEqual(pre_ok, cur_ok);
        if (pre_ok) try testing.expectEqual(pre_v, cur_v);
    }

    // Redo: swaps in-place again, state becomes post
    slot_mod.swapDiffInState(diff_buf[0..diff_count], &current);

    inline for (@typeInfo(test_RegTag).@"enum".field_values) |value| {
        const tag: test_RegTag = @fromBackingInt(@intCast(value));
        var cur_v: u32 = 0;
        var cur_ok: bool = false;
        current.readField(tag, &cur_v, &cur_ok);

        var post_v: u32 = 0;
        var post_ok: bool = false;
        post.readField(tag, &post_v, &post_ok);

        try testing.expectEqual(post_ok, cur_ok);
        if (post_ok) try testing.expectEqual(post_v, cur_v);
    }
}

test "window slot: compact delta for realistic instruction (PC + R0 change)" {
    var pre: test_ArchState = .{};
    pre.regs.pc = 0x0800_0100;
    pre.regs.low[0] = 42;

    var post = pre;
    post.regs.pc = 0x0800_0104;
    post.regs.low[0] = 100;

    var diff_buf: [16]test_RegDiff = undefined;
    const count = slot_mod.diffArch(&pre, &post, &diff_buf);

    // Only 2 fields changed
    try testing.expectEqual(@as(usize, 2), count);

    var current = post;
    slot_mod.swapDiffInState(diff_buf[0..count], &current);

    try testing.expectEqual(@as(u32, 0x0800_0100), current.regs.pc);
    try testing.expectEqual(@as(u32, 42), current.regs.low[0]);

    // Redo
    slot_mod.swapDiffInState(diff_buf[0..count], &current);
    try testing.expectEqual(@as(u32, 0x0800_0104), current.regs.pc);
    try testing.expectEqual(@as(u32, 100), current.regs.low[0]);
}

test "window slot: slot counters round trip exactly through undo/redo" {
    var pre: test_ArchState = .{};
    pre.slots = 1000;
    pre.retired = 950;
    pre.sync_entries = 50;

    var post = pre;
    post.slots = 1001;
    post.retired = 951;
    post.sync_entries = 50;

    var diff_buf: [16]test_RegDiff = undefined;
    const count = slot_mod.diffArch(&pre, &post, &diff_buf);

    // Only slots and retired changed (2 u64 counters = 2 lo words modified)
    try testing.expectEqual(@as(usize, 2), count);

    var current = post;
    slot_mod.swapDiffInState(diff_buf[0..count], &current);
    try testing.expectEqual(@as(u64, 1000), current.slots);
    try testing.expectEqual(@as(u64, 950), current.retired);
    try testing.expectEqual(@as(u64, 50), current.sync_entries);

    // Redo
    slot_mod.swapDiffInState(diff_buf[0..count], &current);
    try testing.expectEqual(@as(u64, 1001), current.slots);
    try testing.expectEqual(@as(u64, 951), current.retired);
    try testing.expectEqual(@as(u64, 50), current.sync_entries);
}
