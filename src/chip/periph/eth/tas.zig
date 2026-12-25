//! ETHA's TAS registers and indirect gate-list RAM (HUM Ch 32.3.5, 32.4.2).
//!
//! TAS programming flows (RAM reset, entry learn/read, schedule setting,
//! enable/disable) are usable only in CONFIG and OPERATION modes (HUM Table
//! 32.4 and Figures 32.8, 32.11-32.15). Writes made in DISABLE or RESET mode
//! are silently dropped, leaving EATASRIRM.TASRR clear and EATASGRR/EATASCTM
//! at their previous values.
//!
//! EATASCTM (TASOCT) reports the cycle time of the ongoing schedule, not the
//! configured one (HUM 32.3.5.12, 32.5.1.6). EATASCTC, EATASENCi, EATASCTENC,
//! and EATASCSTC0/1 are copied into their monitoring registers when the
//! schedule is taken into operation: when TASE is set, or TASCC requests a
//! change, while the agent is in OPERATION, or when the agent enters
//! OPERATION with TASE already set. In CONFIG mode nothing runs, so the
//! monitor stays 0 and EATASC.TASCI reads 1 while TASE is set. Clearing TASE
//! stops the schedule; entering RESET clears control and monitor registers
//! while holding gate-list RAM contents.
const std = @import("std");

const eth_mode = @import("mode.zig");
const lanes = @import("../lanes.zig");

pub const reg = struct {
    pub const start: u32 = 0x0300;
    pub const config: u32 = 0x0300;
    const initial_gates: u32 = 0x0304;
    pub const entry_counts: u32 = 0x0320;
    const cut_through_entries: u32 = 0x0340;
    pub const oper_entry_counts: u32 = 0x0360;
    const oper_cut_through_entries: u32 = 0x0380;
    pub const cycle_start_low: u32 = 0x03a0;
    const cycle_start_high: u32 = 0x03a4;
    pub const cycle_start_monitor_low: u32 = 0x03a8;
    const cycle_start_monitor_high: u32 = 0x03ac;
    pub const cycle_time: u32 = 0x03b0;
    pub const cycle_monitor: u32 = 0x03b4;
    pub const learn_address: u32 = 0x03c0;
    pub const learn_data: u32 = 0x03c4;
    pub const learn_status: u32 = 0x03c8;
    pub const read_address: u32 = 0x03d0;
    pub const read_result: u32 = 0x03d4;
    const calibration: u32 = 0x03e0;
    pub const ram_init: u32 = 0x03e4;
    pub const status: u32 = 0x03e8;
    pub const end: u32 = 0x03ec;
    pub const span: u32 = end - start;
    const ram_entries: usize = 256;
    pub const class_count: u32 = 8;
    const gate_time_mask: u32 = 0x0fff_ffff;
    pub const gate_state: u32 = 1 << 28;
    pub const busy: u32 = 1 << 31;
    pub const ram_init_request: u32 = 1;
    pub const ram_ready: u32 = 1 << 1;
    pub const tas_enable: u32 = 1;
    pub const config_change: u32 = 1 << 1;
    pub const config_impossible: u32 = 1 << 2;
    const timer_select: u32 = 1 << 8;
    const entry_count_mask: u32 = 0x01ff;
    const initial_gates_mask: u32 = 0x01ff;
    const calibration_mask: u32 = 0xffff;
    pub const all_gates_open: u32 = 0x01ff;
    pub const tas_ongoing: u32 = 1 << 16;
};

const word_count = reg.span / 4;

/// Registers and gate RAM for one ETHA port.
pub const Tas = struct {
    base: u32,
    words: [word_count]u32 = @splat(0),
    ram: [reg.ram_entries]u32 = @splat(0),
    writes: u32 = 0,
    resets: u32 = 0,
    learns: u32 = 0,
    reads: u32 = 0,
    /// Writes dropped because the port was in DISABLE or RESET mode.
    refused_mode: u32 = 0,
    /// Current ETHA operating mode (resets to DISABLE per HUM Table 32.4).
    mode: eth_mode.Mode = .disable,
    /// EATASRIRM.TASRR: asserted after a completed TAS RAM reset.
    ram_ready: bool = false,
    /// EATASSM.TASSO: whether the TAS scheduler is currently running.
    tasso: bool = false,
    /// TASOCT: the cycle time the ongoing schedule took into operation.
    oper_cycle: u32 = 0,

    pub fn init(base: u32) Tas {
        return .{ .base = base };
    }

    pub fn read(self: *Tas, address: u32, width: u3) u32 {
        const relative = address -% self.base;
        const offset = lanes.word(relative);
        const whole = switch (offset) {
            reg.config => self.configWord(),
            reg.cycle_monitor => self.oper_cycle,
            reg.learn_status, reg.read_result => self.word(offset) & ~reg.busy,
            reg.ram_init => if (self.ram_ready) reg.ram_ready else 0,
            reg.status => self.statusWord(),
            else => self.word(offset),
        };
        return lanes.part(whole, lanes.lane(relative), width);
    }

    pub fn write(self: *Tas, address: u32, width: u3, value: u32) void {
        if (!self.writable()) {
            self.refused_mode +%= 1;
            return;
        }
        const relative = address -% self.base;
        const offset = lanes.word(relative);
        if (offset < reg.start or offset >= reg.end) return;
        if (isReadOnly(offset)) return;
        self.writes +%= 1;
        const asked = lanes.merge(self.word(offset), lanes.lane(relative), width, value);
        self.applyWrite(offset, asked);
    }

    pub fn quiet(self: *const Tas) bool {
        return self.writes == 0 and self.resets == 0 and self.learns == 0 and
            self.reads == 0 and self.refused_mode == 0;
    }

    /// The agent's mode machine moved to `mode`.
    pub fn enterMode(self: *Tas, mode: eth_mode.Mode) void {
        const was_operating = self.mode == .operation;
        self.mode = mode;
        if (mode == .reset) {
            self.resetControlAndMonitors();
            return;
        }
        if (mode == .operation and !was_operating and self.enabled()) self.apply();
    }

    fn writable(self: *const Tas) bool {
        return self.mode == .config or self.mode == .operation;
    }

    fn applyWrite(self: *Tas, offset: u32, asked: u32) void {
        if (isEntryCount(offset)) {
            self.setWord(offset, asked & reg.entry_count_mask);
            return;
        }
        switch (offset) {
            reg.config => self.setConfig(asked),
            reg.initial_gates => self.setWord(offset, asked & reg.initial_gates_mask),
            reg.cut_through_entries => self.setWord(offset, asked & reg.entry_count_mask),
            reg.learn_address => self.setWord(offset, asked & 0xff),
            reg.learn_data => self.learn(asked),
            reg.read_address => self.readEntry(asked & 0xff),
            reg.calibration => self.setWord(offset, asked & reg.calibration_mask),
            reg.ram_init => self.resetRam(asked),
            else => self.setWord(offset, asked),
        }
    }

    fn word(self: *const Tas, offset: u32) u32 {
        if (offset < reg.start or offset >= reg.end) return 0;
        return self.words[(offset - reg.start) / 4];
    }

    fn setWord(self: *Tas, offset: u32, value: u32) void {
        if (offset < reg.start or offset >= reg.end) return;
        self.words[(offset - reg.start) / 4] = value;
    }

    fn configWord(self: *const Tas) u32 {
        const base_word = self.word(reg.config);
        return if (self.enabled() and !self.tasso) base_word | reg.config_impossible else base_word;
    }

    fn statusWord(self: *const Tas) u32 {
        return reg.all_gates_open | if (self.tasso) reg.tas_ongoing else 0;
    }

    fn learn(self: *Tas, value: u32) void {
        const address = self.word(reg.learn_address) & 0xff;
        const entry = value & (reg.gate_time_mask | reg.gate_state);
        self.ram[address] = entry;
        self.setWord(reg.learn_data, entry);
        self.setWord(reg.learn_status, 0);
        self.learns +%= 1;
    }

    fn readEntry(self: *Tas, address: u32) void {
        self.setWord(reg.read_address, address);
        self.setWord(reg.read_result, self.ram[address]);
        self.reads +%= 1;
    }

    fn resetRam(self: *Tas, value: u32) void {
        if (value & reg.ram_init_request == 0) return;
        self.ram = @as([reg.ram_entries]u32, @splat(0));
        self.ram_ready = true;
        self.setWord(reg.ram_init, reg.ram_ready);
        self.resets +%= 1;
    }

    fn resetControlAndMonitors(self: *Tas) void {
        self.setWord(reg.config, 0);
        self.setWord(reg.ram_init, 0);
        self.setWord(reg.learn_status, 0);
        self.setWord(reg.read_result, 0);
        self.setWord(reg.oper_cut_through_entries, 0);
        self.setWord(reg.cycle_start_monitor_low, 0);
        self.setWord(reg.cycle_start_monitor_high, 0);
        for (0..reg.class_count) |index| {
            self.setWord(reg.oper_entry_counts + 4 * @as(u32, @intCast(index)), 0);
        }
        self.ram_ready = false;
        self.tasso = false;
        self.oper_cycle = 0;
    }

    fn setConfig(self: *Tas, value: u32) void {
        const was = self.enabled();
        const writable_bits = reg.tas_enable | reg.timer_select;
        self.setWord(reg.config, value & writable_bits);
        if (!self.enabled()) {
            self.tasso = false;
            self.oper_cycle = 0;
            return;
        }
        if (!was or value & reg.config_change != 0) self.apply();
    }

    fn enabled(self: *const Tas) bool {
        return self.word(reg.config) & reg.tas_enable != 0;
    }

    /// Take the configured schedule into operation when the agent runs.
    fn apply(self: *Tas) void {
        if (self.mode != .operation) return;
        self.tasso = true;
        self.oper_cycle = self.word(reg.cycle_time);
        for (0..reg.class_count) |index| {
            const delta = 4 * @as(u32, @intCast(index));
            self.setWord(reg.oper_entry_counts + delta, self.word(reg.entry_counts + delta));
        }
        self.setWord(reg.oper_cut_through_entries, self.word(reg.cut_through_entries));
        const start_time = (@as(u64, self.word(reg.cycle_start_high)) << 32) | self.word(reg.cycle_start_low);
        const next_start = start_time +% self.oper_cycle;
        self.setWord(reg.cycle_start_monitor_low, @truncate(next_start));
        self.setWord(reg.cycle_start_monitor_high, @truncate(next_start >> 32));
    }
};

fn isEntryCount(offset: u32) bool {
    return offset >= reg.entry_counts and offset < reg.entry_counts + 4 * reg.class_count;
}

fn isOperEntryCount(offset: u32) bool {
    return offset >= reg.oper_entry_counts and offset < reg.oper_entry_counts + 4 * reg.class_count;
}

fn isReadOnly(offset: u32) bool {
    if (isOperEntryCount(offset)) return true;
    return switch (offset) {
        reg.oper_cut_through_entries,
        reg.cycle_start_monitor_low,
        reg.cycle_start_monitor_high,
        reg.cycle_monitor,
        reg.learn_status,
        reg.read_result,
        reg.status,
        => true,
        else => false,
    };
}

test "out-of-window writes in CONFIG mode are ignored and leave Tas quiet" {
    var tas = Tas.init(0x403C_A000);
    tas.enterMode(.config);
    tas.write(0x403C_A000, 4, 0x1234_5678);
    tas.write(0x403C_A000 + reg.end, 4, 0x1234_5678);
    try std.testing.expect(tas.quiet());
    try std.testing.expectEqual(@as(u32, 0), tas.writes);
}
