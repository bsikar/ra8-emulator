//! MIPI DSI host: the panel side of the D-PHY, so the link status the
//! command path reads is the link it actually programmed.
//!
//! One window at 0x4034_6000 (ra8_hal/regs/mipi_dsi.zig, ra8_mipi_dsi_base_addr_s,
//! below the D-PHY at 0x4034_6C00 this block drives). Nothing modelled it, so
//! every access fell through to the sparse register file, and that register
//! file answers an unwritten cell by alternating 0 and all-ones so a ready-bit
//! poll of either polarity completes. For a wait loop that is a kindness. For
//! a status word somebody DECODES it is poison.
//!
//! THE BUG WITH TEETH. LINKSR at +0x010 is read-only and the firmware never
//! writes it, so it alternated. internal_check_link_state (ra8_hal/mipi_dsi_cmd.zig
//! line 282) reads it once per ra8_mipi_dsi_send_command and rejects the
//! command outright when SQ0RUN or SQ1RUN is up, or when VRUN is up and the
//! command is low-power. On the all-ones read every one of those bits is up,
//! so every other send_command came back busy or invalid-state on a link that
//! was idle, and which one depended only on how many times anything else had
//! read the cell first.
//!
//! Quieter, same cause: ra8_mipi_dsi_video_stop waits for VMSR.STOP and
//! ra8_mipi_dsi_hs_clock_start waits for PLSR.CLLP2HS, and the alternating
//! cell satisfied both on the second poll whether or not video had ever run
//! or the clock had ever started.
//!
//!   ISR    (+0x000)  interrupt status
//!   LINKSR (+0x010)  link status, read-only, derived here
//!   TXSETR (+0x100)  lane enable and count
//!   HSCLKSETR (+0x104)  HS clock start and continuous mode
//!   ULPSCR (+0x10C)  ULPS enter and exit pulses
//!   RSTCR  (+0x110)  software reset control
//!   RSTSR  (+0x114)  software reset status, read-only, derived here
//!   PLSR/PLSCR (+0x320/+0x324)  PHY lane status and its clear
//!   VMSET0R (+0x400)  video mode start and stop
//!   VMSR/VMSCR (+0x410/+0x414)  video mode status and its clear
//!   SQCH0SET0R (+0x5C0), SQCH0SR/SCR (+0x5D0/+0x5D4)
//!   SQCH1SET0R (+0x600), SQCH1SR/SCR (+0x610/+0x614)
//!
//! NOT MODELLED, AND NOT GUESSED: the link itself. No panel answers here, so
//! a sequence channel completes inside the store that starts it rather than
//! after a modelled transfer time, nothing ever lands in the receive slots,
//! and the ack-and-error and fatal-error latches stay clear because only a
//! peer can raise them. Neither tree carries a lane settle time or a
//! descriptor execution time, so inventing one would only move the lie.
//! Descriptors, payload words and the timeout registers are a plain shadow:
//! the driver reads back what it wrote, which is what it does on silicon too.
const std = @import("std");

pub const dcs = @import("dcs.zig");
pub const link = @import("link.zig");
const periph = @import("../../registry.zig");

/// Host geometry. The bus folds the Non-secure alias at 0x5034_6000 onto
/// this base.
pub const win_base: u32 = 0x4034_6000;
/// ra8_mipi_dsi_window_bytes, SQCH1DSC[7] inclusive.
pub const win_span: u32 = 0x880;

pub const off = struct {
    pub const linksr: u32 = 0x010;
    pub const hsclksetr: u32 = 0x104;
    pub const ulpscr: u32 = 0x10C;
    pub const rstcr: u32 = 0x110;
    pub const rstsr: u32 = 0x114;
    pub const plsr: u32 = 0x320;
    pub const plscr: u32 = 0x324;
    pub const vmset0r: u32 = 0x400;
    pub const vmsr: u32 = 0x410;
    pub const vmscr: u32 = 0x414;
    pub const sqch0set0r: u32 = 0x5C0;
    pub const sqch0sr: u32 = 0x5D0;
    pub const sqch0scr: u32 = 0x5D4;
    pub const sqch1set0r: u32 = 0x600;
    pub const sqch1sr: u32 = 0x610;
    pub const sqch1scr: u32 = 0x614;
};

/// One sequence channel: the descriptor engine the command path pulses.
pub const Channel = struct {
    /// What SQCHnSR reports, latched until SQCHnSCR takes it down.
    latched: u32 = 0,
    /// Sequences started on this channel.
    sends: u32 = 0,
    /// Starts taken with no HS clock running, which on a bench is a command
    /// posted into a link that cannot carry it.
    dark_sends: u32 = 0,

    /// A sequence runs to completion inside the store that starts it, so
    /// RUNNING is never observable and the finish flags are up on the next
    /// read. The alternative would be a transfer time neither tree states.
    fn start(self: *Channel, clock_running: bool) void {
        self.sends +%= 1;
        if (!clock_running) self.dark_sends +%= 1;
        self.latched |= link.sequence.finished;
    }

    fn clear(self: *Channel, written: u32) void {
        self.latched &= ~written;
    }
};

/// The host: the registers this model interprets, a shadow for the rest of
/// the window, and what the run should be told about it.
pub const MipiDsi = struct {
    hsclksetr: u32 = 0,
    vmset0r: u32 = 0,
    rstcr: u32 = 0,
    /// PLSR event bits, latched until PLSCR clears them.
    phy_latched: u32 = 0,
    /// VMSR event bits, latched until VMSCR clears them.
    video_latched: u32 = 0,
    video_running: bool = false,
    clock_ulps: bool = false,
    data_ulps: bool = false,
    channel: [2]Channel = .{ .{}, .{} },
    /// Every other word in the window.
    shadow: [win_span]u8 = @splat(0),
    /// Reads of LINKSR, which is the gate every command passes through.
    link_reads: u32 = 0,
    /// Reads of PLSR and VMSR, which are the two driver wait loops.
    phy_polls: u32 = 0,
    video_polls: u32 = 0,
    /// Stores aimed at a read-only word.
    refused: u32 = 0,
    hs_starts: u32 = 0,
    hs_stops: u32 = 0,
    video_starts: u32 = 0,
    video_stops: u32 = 0,
    /// Stops asked for with video not running.
    idle_stops: u32 = 0,
    resets: u32 = 0,
    ulps_entries: u32 = 0,
    ulps_exits: u32 = 0,
    dcs_commands: u32 = 0,
    dcs_hook: ?dcs.Hook = null,

    pub fn init() MipiDsi {
        return .{};
    }

    pub fn attachDcs(self: *MipiDsi, hook: dcs.Hook) void {
        self.dcs_hook = hook;
    }

    pub fn quiet(self: *const MipiDsi) bool {
        return self.link_reads == 0 and self.phy_polls == 0 and self.video_polls == 0 and
            self.refused == 0 and self.hs_starts == 0 and self.video_starts == 0 and
            self.resets == 0 and self.sends() == 0;
    }

    pub fn sends(self: *const MipiDsi) u32 {
        return self.channel[0].sends +% self.channel[1].sends;
    }

    fn darkSends(self: *const MipiDsi) u32 {
        return self.channel[0].dark_sends +% self.channel[1].dark_sends;
    }

    pub fn lanes(self: *const MipiDsi) link.Lanes {
        return .{
            .hs_clock = link.clockRunning(self.hsclksetr),
            .clock_ulps = self.clock_ulps,
            .data_ulps = self.data_ulps,
        };
    }

    pub fn continuous(self: *const MipiDsi) bool {
        return link.continuousClock(self.hsclksetr);
    }

    pub fn inReset(self: *const MipiDsi) bool {
        return link.inReset(self.rstcr);
    }

    /// LINKSR as it stands right now, without counting a read.
    fn linksr(self: *const MipiDsi) u32 {
        return link.linkWord(false, false, self.video_running, self.lanes());
    }

    fn plsr(self: *const MipiDsi) u32 {
        return link.phyWord(self.lanes(), self.phy_latched);
    }

    pub fn vmsr(self: *const MipiDsi) u32 {
        return link.videoWord(self.video_running, self.video_latched);
    }

    fn readWord(self: *MipiDsi, local: u32) u32 {
        return switch (local) {
            off.linksr => blk: {
                self.link_reads +%= 1;
                break :blk self.linksr();
            },
            off.hsclksetr => self.hsclksetr,
            off.rstcr => self.rstcr,
            off.rstsr => link.resetWord(self.inReset(), self.lanes()),
            off.plsr => blk: {
                self.phy_polls +%= 1;
                break :blk self.plsr();
            },
            off.vmset0r => self.vmset0r,
            off.vmsr => blk: {
                self.video_polls +%= 1;
                break :blk self.vmsr();
            },
            off.sqch0sr => self.channel[0].latched,
            off.sqch1sr => self.channel[1].latched,
            else => self.shadowWord(local),
        };
    }

    fn writeWord(self: *MipiDsi, local: u32, value: u32) void {
        switch (local) {
            // Read-only: the host owns these.
            off.linksr, off.rstsr, off.plsr, off.vmsr, off.sqch0sr, off.sqch1sr => self.refused +%= 1,
            off.hsclksetr => self.setClock(value),
            off.ulpscr => self.pulseUlps(value),
            off.rstcr => self.setReset(value),
            off.plscr => self.phy_latched &= ~value,
            off.vmset0r => self.setVideo(value),
            off.vmscr => self.video_latched &= ~value,
            off.sqch0set0r => self.setSequence(0, value),
            off.sqch0scr => self.channel[0].clear(value),
            off.sqch1set0r => self.setSequence(1, value),
            off.sqch1scr => self.channel[1].clear(value),
            dcs.off.rxscr => self.setShadowWord(dcs.off.rxsr, self.shadowWord(dcs.off.rxsr) & ~value),
            dcs.off.rxrsscr => self.setShadowWord(dcs.off.rxrssr, self.shadowWord(dcs.off.rxrssr) & ~value),
            else => self.setShadowWord(local, value),
        }
    }

    /// Clock-lane transition latches on edge.
    fn setClock(self: *MipiDsi, value: u32) void {
        const was_on = link.clockRunning(self.hsclksetr);
        self.hsclksetr = value;
        const now_on = link.clockRunning(value);
        if (!was_on and now_on) {
            self.hs_starts +%= 1;
            self.phy_latched |= link.phy.cllp2hs;
        } else if (was_on and !now_on) {
            self.hs_stops +%= 1;
            self.phy_latched |= link.phy.clhs2lp;
        }
    }

    /// ULPSCR pulses.
    fn pulseUlps(self: *MipiDsi, value: u32) void {
        if (value & link.ulps.clent != 0) {
            self.clock_ulps = true;
            self.phy_latched |= link.phy.clulpent;
            self.ulps_entries +%= 1;
        }
        if (value & link.ulps.clexit != 0) {
            self.clock_ulps = false;
            self.phy_latched |= link.phy.clulpext;
            self.ulps_exits +%= 1;
        }
        if (value & link.ulps.dlent != 0) {
            self.data_ulps = true;
            self.phy_latched |= link.phy.dlulpent;
            self.ulps_entries +%= 1;
        }
        if (value & link.ulps.dlexit != 0) {
            self.data_ulps = false;
            self.phy_latched |= link.phy.dlulpext;
            self.ulps_exits +%= 1;
        }
    }

    /// RSTCR.SWRST held reset.
    fn setReset(self: *MipiDsi, value: u32) void {
        const was_held = self.inReset();
        self.rstcr = value;
        if (!was_held and self.inReset()) {
            self.resets +%= 1;
            self.hsclksetr = 0;
            self.vmset0r = 0;
            self.video_running = false;
            self.clock_ulps = false;
            self.data_ulps = false;
            self.phy_latched = 0;
            self.video_latched = 0;
            self.channel[0].latched = 0;
            self.channel[1].latched = 0;
        }
    }

    fn setVideo(self: *MipiDsi, value: u32) void {
        self.vmset0r = value;
        if (link.startRequested(value)) {
            self.video_running = true;
            self.video_latched |= link.video.virdy;
            self.video_starts +%= 1;
        }
        if (link.stopRequested(value)) {
            if (!self.video_running) self.idle_stops +%= 1;
            self.video_running = false;
            self.video_latched |= link.video.stop;
            self.video_stops +%= 1;
        }
    }

    fn setSequence(self: *MipiDsi, index: usize, value: u32) void {
        self.setShadowWord(if (index == 0) off.sqch0set0r else off.sqch1set0r, value);
        if (!link.sequenceStarted(value)) return;
        self.channel[index].start(link.clockRunning(self.hsclksetr));
        if (self.dcs_hook) |hook| {
            const cmd = dcs.decode(&self.shadow, @intCast(index));
            self.dcs_commands +%= 1;
            dcs.publishReply(&self.shadow, &cmd, hook.dispatch(&cmd));
        }
    }

    fn shadowWord(self: *const MipiDsi, local: u32) u32 {
        var value: u32 = 0;
        var index: u32 = 0;
        while (index < 4 and local + index < win_span) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            value |= @as(u32, self.shadow[local + index]) << shift;
        }
        return value;
    }

    fn setShadowWord(self: *MipiDsi, local: u32, value: u32) void {
        var index: u32 = 0;
        while (index < 4 and local + index < win_span) : (index += 1) {
            const shift: u5 = @intCast(index * 8);
            self.shadow[local + index] = @truncate(value >> shift);
        }
    }

    /// 32-bit word-backed read.
    pub fn read(self: *MipiDsi, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const word = offset & ~@as(u32, 3);
        const shift: u5 = @intCast((offset & 3) * 8);
        const value = self.readWord(word) >> shift;
        return switch (width) {
            1 => value & 0xFF,
            2 => value & 0xFFFF,
            else => value,
        };
    }

    pub fn write(self: *MipiDsi, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const word = offset & ~@as(u32, 3);
        if (width == 4 and offset == word) {
            self.writeWord(word, value);
            return;
        }
        const shift: u5 = @intCast((offset & 3) * 8);
        const mask: u32 = switch (width) {
            1 => @as(u32, 0xFF) << shift,
            2 => @as(u32, 0xFFFF) << shift,
            else => @as(u32, 0xFFFF_FFFF) << shift,
        };
        const merged = (self.readWordQuiet(word) & ~mask) | ((value << shift) & mask);
        self.writeWord(word, merged);
    }

    /// The same read the bus would do, without counting a poll: a byte store
    /// into a word is not firmware waiting on the link.
    fn readWordQuiet(self: *MipiDsi, local: u32) u32 {
        return switch (local) {
            off.linksr => self.linksr(),
            off.plsr => self.plsr(),
            off.vmsr => self.vmsr(),
            else => self.readWord(local),
        };
    }

    pub fn block(self: *MipiDsi) periph.Block {
        return .{
            .name = "MIPI-DSI",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *MipiDsi = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *MipiDsi = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

test "a fresh host is quiet and reports an idle link" {
    var part = dsi.MipiDsi.init();
    try std.testing.expect(part.quiet());
    try std.testing.expectEqual(@as(u32, 0), part.linksr());
    try std.testing.expectEqual(@as(u32, 0), part.sends());
}

test "LINKSR stays clear on an idle link however many times it is read" {
    var part = dsi.MipiDsi.init();
    var seen: u32 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        seen |= at(&part, dsi.off.linksr);
    }
    // The whole point of this block: the sparse register file alternated
    // 0 and all-ones here, and internal_check_link_state read the all-ones
    // as a busy sequence channel and refused the command.
    try std.testing.expectEqual(@as(u32, 0), seen);
    try std.testing.expectEqual(@as(u32, 8), part.link_reads);
}

test "video mode running is the only thing that raises VRUN" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.vmset0r, rule.video_control.vstart);
    try std.testing.expect(at(&part, dsi.off.linksr) & rule.link.vrun != 0);
    put(&part, dsi.off.vmset0r, rule.video_control.vstop);
    try std.testing.expect(at(&part, dsi.off.linksr) & rule.link.vrun == 0);
}

test "starting the HS clock latches CLLP2HS, which is the driver's wait" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.cllp2hs != 0);
    try std.testing.expectEqual(@as(u32, 1), part.hs_starts);
    try std.testing.expect(at(&part, dsi.off.linksr) & rule.link.hsbusy != 0);
}

test "stopping the HS clock latches CLHS2LP and parks the lanes" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    put(&part, dsi.off.plscr, rule.phy.events);
    put(&part, dsi.off.hsclksetr, 0);
    const word = at(&part, dsi.off.plsr);
    try std.testing.expect(word & rule.phy.clhs2lp != 0);
    try std.testing.expect(word & rule.phy.cllp2hs == 0);
    try std.testing.expect(word & rule.phy.clstp != 0);
    try std.testing.expectEqual(@as(u32, 1), part.hs_stops);
}

test "the clock transition latches on the edge, not on every store" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    put(&part, dsi.off.plscr, rule.phy.events);
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start | rule.hs_clock.continuous);
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.cllp2hs == 0);
    try std.testing.expectEqual(@as(u32, 1), part.hs_starts);
    try std.testing.expect(part.continuous());
}

test "PLSCR clears only the event bits it names" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    put(&part, dsi.off.hsclksetr, 0);
    put(&part, dsi.off.plscr, rule.phy.cllp2hs);
    const word = at(&part, dsi.off.plsr);
    try std.testing.expect(word & rule.phy.cllp2hs == 0);
    try std.testing.expect(word & rule.phy.clhs2lp != 0);
}

test "video start raises VIRDY and video stop raises STOP" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.vmset0r, rule.video_control.vstart);
    try std.testing.expect(at(&part, dsi.off.vmsr) & rule.video.virdy != 0);
    try std.testing.expect(at(&part, dsi.off.vmsr) & rule.video.running != 0);
    put(&part, dsi.off.vmset0r, rule.video_control.vstop);
    const word = at(&part, dsi.off.vmsr);
    try std.testing.expect(word & rule.video.stop != 0);
    try std.testing.expect(word & rule.video.running == 0);
    put(&part, dsi.off.vmscr, rule.video.events);
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.vmsr));
    try std.testing.expectEqual(@as(u32, 1), part.video_starts);
    try std.testing.expectEqual(@as(u32, 1), part.video_stops);
}

test "a stop asked for with video idle is counted as one" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.vmset0r, rule.video_control.vstop);
    try std.testing.expectEqual(@as(u32, 1), part.idle_stops);
}

test "a sequence start finishes inside the store and reports both flags" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    put(&part, dsi.off.sqch1set0r, rule.sequence.start | rule.sequence.chsel);
    const word = at(&part, dsi.off.sqch1sr);
    try std.testing.expect(word & rule.sequence.aactfin != 0);
    try std.testing.expect(word & rule.sequence.adesfin != 0);
    try std.testing.expect(word & rule.sequence.running == 0);
    // And the link is free again straight away, so the next command passes.
    try std.testing.expect(at(&part, dsi.off.linksr) & rule.link.sq1run == 0);
    try std.testing.expectEqual(@as(u32, 1), part.sends());
    try std.testing.expectEqual(@as(u32, 0), part.darkSends());
}

test "a start with no HS clock running is counted as a dark send" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.sqch0set0r, rule.sequence.start);
    try std.testing.expectEqual(@as(u32, 1), part.darkSends());
}

test "a set0 store without START does not run a sequence" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.sqch0set0r, rule.sequence.chsel);
    try std.testing.expectEqual(@as(u32, 0), part.sends());
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.sqch0sr));
    // It still reads back, the way the driver expects of a setting register.
    try std.testing.expectEqual(rule.sequence.chsel, at(&part, dsi.off.sqch0set0r));
}

test "SQCHnSCR takes the finish flags back down, per channel" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.sqch0set0r, rule.sequence.start);
    put(&part, dsi.off.sqch1set0r, rule.sequence.start);
    put(&part, dsi.off.sqch0scr, rule.sequence.finished);
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.sqch0sr));
    try std.testing.expect(at(&part, dsi.off.sqch1sr) & rule.sequence.aactfin != 0);
}

test "ULPS enter and exit move the lane state and latch their events" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.ulpscr, rule.ulps.dlent);
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.dl0uan == 0);
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.dlulpent != 0);
    put(&part, dsi.off.ulpscr, rule.ulps.dlexit);
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.dl0uan != 0);
    try std.testing.expectEqual(@as(u32, 1), part.ulps_entries);
    try std.testing.expectEqual(@as(u32, 1), part.ulps_exits);
}

test "RSTSR holds everything down while SWRST is asserted" {
    var part = dsi.MipiDsi.init();
    try std.testing.expect(at(&part, dsi.off.rstsr) & rule.reset_status.dl0stp != 0);
    put(&part, dsi.off.rstcr, rule.reset_control.swrst);
    try std.testing.expectEqual(rule.reset_status.all_reset, at(&part, dsi.off.rstsr));
    put(&part, dsi.off.rstcr, 0);
    try std.testing.expect(at(&part, dsi.off.rstsr) & rule.reset_status.all_reset == 0);
    try std.testing.expectEqual(@as(u32, 1), part.resets);
}

test "a software reset puts the link back where reset leaves it" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.hsclksetr, rule.hs_clock.start);
    put(&part, dsi.off.vmset0r, rule.video_control.vstart);
    put(&part, dsi.off.sqch0set0r, rule.sequence.start);
    put(&part, dsi.off.rstcr, rule.reset_control.swrst);
    put(&part, dsi.off.rstcr, 0);
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.linksr));
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.vmsr));
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.sqch0sr));
    try std.testing.expect(at(&part, dsi.off.plsr) & rule.phy.events == 0);
}

test "a store to a read-only status word is refused and counted" {
    var part = dsi.MipiDsi.init();
    put(&part, dsi.off.linksr, 0xFFFF_FFFF);
    put(&part, dsi.off.plsr, 0xFFFF_FFFF);
    put(&part, dsi.off.vmsr, 0xFFFF_FFFF);
    put(&part, dsi.off.rstsr, 0xFFFF_FFFF);
    put(&part, dsi.off.sqch0sr, 0xFFFF_FFFF);
    put(&part, dsi.off.sqch1sr, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 6), part.refused);
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.linksr));
    try std.testing.expectEqual(@as(u32, 0), at(&part, dsi.off.vmsr));
}

test "the rest of the window is a plain shadow the driver reads back" {
    var part = dsi.MipiDsi.init();
    put(&part, 0x780, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), at(&part, 0x780));
    put(&part, 0x210, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), at(&part, 0x210));
}

test "a narrow access is served out of the word it lands in" {
    var part = dsi.MipiDsi.init();
    put(&part, 0x160, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0xDD), part.read(test_base + 0x160, 1));
    try std.testing.expectEqual(@as(u32, 0xBB), part.read(test_base + 0x162, 1));
    try std.testing.expectEqual(@as(u32, 0xCCDD), part.read(test_base + 0x160, 2));
    part.write(test_base + 0x161, 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0xAABB_11DD), at(&part, 0x160));
}

test "a byte store into a status word does not count as a poll" {
    var part = dsi.MipiDsi.init();
    part.write(test_base + dsi.off.linksr, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), part.link_reads);
    try std.testing.expect(part.refused != 0);
}

test "an access past the window is dropped rather than wrapping" {
    var part = dsi.MipiDsi.init();
    part.write(test_base + dsi.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), part.read(test_base + dsi.win_span, 4));
    try std.testing.expect(part.quiet());
}

test "the block advertises the window the bus needs" {
    var part = dsi.MipiDsi.init();
    const b = part.block();
    try std.testing.expectEqual(test_base, b.base);
    try std.testing.expectEqual(dsi.win_span, b.size);
    try std.testing.expectEqualStrings("MIPI-DSI", b.name);
}

test "unaligned 32-bit store preserves untouched low register bytes" {
    var block = dsi.MipiDsi.init();
    put(&block, dsi.off.hsclksetr, 0x1122_3344);
    block.write(test_base + dsi.off.hsclksetr + 1, 4, 0x00AA_BBCC);
    try std.testing.expectEqual(@as(u32, 0xAABB_CC44), at(&block, dsi.off.hsclksetr));
}

test "MIPI-DSI DCS hook decodes SQCH0 descriptor and populates RXPPD/RXRSSR" {
    const Panel = struct {
        seen_dt: u8 = 0,
        seen_cmd: u8 = 0,
        fn onCmd(ctx: *anyopaque, cmd: *const dsi.dcs.Command) dsi.dcs.Reply {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.seen_dt = cmd.data_type;
            s.seen_cmd = cmd.data0;
            var rep: dsi.dcs.Reply = .{ .data_type = 0x21, .len = 2 };
            rep.bytes[0] = 0x9C;
            rep.bytes[1] = 0x00;
            return rep;
        }
    };
    var host = dsi.MipiDsi.init();
    var panel: Panel = .{};
    host.attachDcs(.{ .ctx = &panel, .commandFn = Panel.onCmd });
    host.write(dsi.win_base + dsi.dcs.off.sqch0dsc, 4, 0x0A | (@as(u32, 0x06) << 16) | (@as(u32, 2) << 26));
    host.write(dsi.win_base + dsi.off.sqch0set0r, 4, 1);
    try std.testing.expectEqual(@as(u8, 0x06), panel.seen_dt);
    try std.testing.expectEqual(@as(u8, 0x0A), panel.seen_cmd);
    try std.testing.expect(host.read(dsi.win_base + dsi.dcs.off.rxrssr, 4) & dsi.dcs.bits.rxrssr_slt0vld != 0);
    try std.testing.expectEqual(@as(u32, 0x9C), host.read(dsi.win_base + dsi.dcs.off.rxppd0r, 4));
}

test {
    _ = dcs;
    _ = link;
}

const chip_self = @This();

const dsi = @This();

const rule = chip_self.link;

const test_base = dsi.win_base;

fn at(part: *dsi.MipiDsi, offset: u32) u32 {
    return part.read(test_base + offset, 4);
}

fn put(part: *dsi.MipiDsi, offset: u32, value: u32) void {
    part.write(test_base + offset, 4, value);
}
