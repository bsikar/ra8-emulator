//! Synchronized dual-ISA co-simulation scheduler (RA8EMU-1468).
//!
//! Couples an RA8 Armv8.1-M run loop (via `src/chip/core/tick.zig`'s `Tick`
//! vtable or a standalone `HostHook`) to the ESP32-C6 RV32IMC core on a single
//! deterministic timeline using exact integer Bresenham clock-ratio scaling
//! (zero floating-point drift).
const std = @import("std");

const cpu_mod = @import("cpu.zig");
const esp32c6 = @import("esp32c6.zig");
const Guest = @import("../cpu/memory/guest/guest.zig").Guest;
const Tick = @import("../tick.zig").Tick;

/// Exact rational clock relationship between the RA8 host and RV32IMC target.
const ClockRatio = struct {
    ra8_hz: u64,
    rv32_hz: u64,

    const ra8d2_1ghz_c6_160mhz: ClockRatio = .{
        .ra8_hz = 1_000_000_000,
        .rv32_hz = 160_000_000,
    };

    const ra8d2_480mhz_c6_160mhz: ClockRatio = .{
        .ra8_hz = 480_000_000,
        .rv32_hz = 160_000_000,
    };

    const equal_1_1: ClockRatio = .{
        .ra8_hz = 1,
        .rv32_hz = 1,
    };
};

/// Optional host-side vtable for standalone dual-ISA round execution.
const HostHook = struct {
    context: *anyopaque,
    stepFn: *const fn (ctx: *anyopaque, budget_cycles: u32) anyerror!u32,
    onC6IrqFn: ?*const fn (ctx: *anyopaque) void = null,
};

const RoundReport = struct {
    ra8_cycles: u32,
    rv32_budget: u32,
    rv32_steps: u32,
    rv32_outcome: cpu_mod.StepOutcome,
    host_irq_raised: bool,
};

/// Deterministic dual-ISA co-simulation coordinator.
const CoSim = struct {
    cpu: *cpu_mod.Cpu,
    c6: *esp32c6.Esp32C6,
    ratio: ClockRatio = ClockRatio.ra8d2_1ghz_c6_160mhz,
    accum: u128 = 0,
    ra8_cycles_total: u64 = 0,
    rv32_budget_total: u64 = 0,
    rv32_steps_total: u64 = 0,
    rounds: u64 = 0,
    host_irqs_delivered: u64 = 0,
    prev_host_irq: bool = false,
    on_host_irq_ctx: ?*anyopaque = null,
    on_host_irq_fn: ?*const fn (ctx: *anyopaque) void = null,

    pub fn init(cpu: *cpu_mod.Cpu, c6: *esp32c6.Esp32C6, ratio: ClockRatio) CoSim {
        return .{ .cpu = cpu, .c6 = c6, .ratio = ratio };
    }

    /// Expose this co-simulator as an RA8 `Tick` chunk-boundary hook.
    fn asTick(self: *CoSim) Tick {
        return .{
            .context = self,
            .tickFn = tickAdapter,
            .dueFn = dueAdapter,
        };
    }

    /// Convert `ra8_cycles` into the exact proportional RV32IMC budget and step
    /// the ESP32-C6 core + SYSTIMER deterministically.
    fn advanceFromRa8(self: *CoSim, ra8_cycles: u32) RoundReport {
        self.rounds += 1;
        self.ra8_cycles_total += ra8_cycles;
        const budget = self.computeRv32Budget(ra8_cycles);
        self.rv32_budget_total += budget;

        const bus_view = self.c6.busView();
        var executed: u32 = 0;
        var outcome: cpu_mod.StepOutcome = .ok;
        while (executed < budget) : (executed += 1) {
            self.c6.tick(1, self.cpu);
            outcome = self.cpu.step(bus_view);
            if (outcome == .ebreak or outcome == .halted) {
                executed += 1;
                break;
            }
        }
        self.rv32_steps_total += executed;

        const irq_now = self.c6.hostIrqAsserted();
        const rising = irq_now and !self.prev_host_irq;
        self.prev_host_irq = irq_now;
        if (rising) {
            self.host_irqs_delivered += 1;
            if (self.on_host_irq_fn) |cb| {
                if (self.on_host_irq_ctx) |ctx| cb(ctx);
            }
        }
        return .{
            .ra8_cycles = ra8_cycles,
            .rv32_budget = budget,
            .rv32_steps = executed,
            .rv32_outcome = outcome,
            .host_irq_raised = rising,
        };
    }

    /// Run one synchronized round: step RA8 host hook, then advance RV32IMC.
    fn stepRound(self: *CoSim, host: HostHook, ra8_budget: u32) anyerror!RoundReport {
        const ra8_actual = try host.stepFn(host.context, ra8_budget);
        const report = self.advanceFromRa8(ra8_actual);
        if (report.host_irq_raised) {
            if (host.onC6IrqFn) |cb| cb(host.context);
        }
        return report;
    }

    fn computeRv32Budget(self: *CoSim, ra8_cycles: u32) u32 {
        if (self.ratio.ra8_hz == 0 or self.ratio.rv32_hz == 0) return 0;
        const denom: u128 = self.ratio.ra8_hz;
        self.accum += @as(u128, ra8_cycles) * @as(u128, self.ratio.rv32_hz);
        const steps = @min(self.accum / denom, @as(u128, std.math.maxInt(u32)));
        self.accum -= steps * denom;
        return @intCast(steps);
    }

    fn tickAdapter(ctx: *anyopaque, _: Guest, instructions: u32) anyerror!void {
        const self: *CoSim = @ptrCast(@alignCast(ctx));
        _ = self.advanceFromRa8(instructions);
    }

    fn dueAdapter(ctx: *anyopaque) u64 {
        const self: *CoSim = @ptrCast(@alignCast(ctx));
        if (!self.c6.sys_enabled or !self.c6.sys_irq_ena) return 0;
        if (self.c6.sys_count >= self.c6.sys_cmp) return 1;
        const rv_rem = self.c6.sys_cmp - self.c6.sys_count;
        if (self.ratio.rv32_hz == 0) return 0;
        const ra8_rem = (@as(u128, rv_rem) * @as(u128, self.ratio.ra8_hz)) / @as(u128, self.ratio.rv32_hz);
        const clamped = @min(@as(u128, std.math.maxInt(u64)), @max(@as(u128, 1), ra8_rem));
        return @intCast(clamped);
    }
};

test "Bresenham clock ratio stays drift-free over 1000 rounds at 1000 MHz : 160 MHz" {
    var sram: [256]u8 = @splat(0);
    var c6 = esp32c6.Esp32C6.init(&sram);
    // Infinite NOP loop: addi x0, x0, 0; jal x0, -4
    try c6.sram.loadWords(esp32c6.map.sram_base, &.{ 0x0000_0013, 0xFFDFF06F });
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(esp32c6.map.sram_base);

    var cosim = CoSim.init(&cpu, &c6, ClockRatio.ra8d2_1ghz_c6_160mhz);
    for (0..1000) |_| {
        _ = cosim.advanceFromRa8(25);
    }
    // 25,000 RA8 cycles * (160/1000) = exact 4,000 RV32 cycles with 0 remainder.
    try std.testing.expectEqual(@as(u64, 25_000), cosim.ra8_cycles_total);
    try std.testing.expectEqual(@as(u64, 4_000), cosim.rv32_budget_total);
    try std.testing.expectEqual(@as(u64, 4_000), cosim.rv32_steps_total);
    try std.testing.expectEqual(@as(u128, 0), cosim.accum);
}

test "synchronized dual-ISA round exchanges SPI frame and triggers host IRQ" {
    var sram: [512]u8 = @splat(0);
    var c6 = esp32c6.Esp32C6.init(&sram);
    // C6 firmware polls STATUS.rx_ready, reads byte, increments by 1 ('Z' -> '['),
    // writes TX_DATA and TX_COMMIT, then spins on EBREAK.
    try c6.sram.loadWords(esp32c6.map.sram_base, &.{
        0x6000_32B7, // lui x5, 0x60003
        0x0042_A303, // poll: lw x6, 4(x5) (STATUS)
        0x0013_7313, // andi x6, x6, 1 (rx_ready)
        0xFE03_0CE3, // beq x6, x0, -8 (poll)
        0x00C2_A383, // lw x7, 0x0C(x5) (RX_DATA)
        0x0013_8393, // addi x7, x7, 1
        0x0072_AA23, // sw x7, 0x14(x5) (TX_DATA)
        0x0010_0413, // addi x8, x0, 1
        0x0082_AC23, // sw x8, 0x18(x5) (TX_COMMIT)
        0x0010_0073, // ebreak
    });
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(esp32c6.map.sram_base);

    var cosim = CoSim.init(&cpu, &c6, ClockRatio.ra8d2_480mhz_c6_160mhz);
    var host: DummyHost = .{ .c6 = &c6 };
    const hook: HostHook = .{
        .context = &host,
        .stepFn = DummyHost.step,
        .onC6IrqFn = DummyHost.onIrq,
    };

    const rep = try cosim.stepRound(hook, 60); // 60 RA8 cycles -> 20 RV32 steps
    try std.testing.expectEqual(@as(u32, 20), rep.rv32_budget);
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, rep.rv32_outcome);
    try std.testing.expect(rep.host_irq_raised);
    try std.testing.expect(host.got_irq);
    try std.testing.expectEqualStrings("[", host.reply[0..host.reply_len]);
    try std.testing.expectEqual(@as(u64, 1), cosim.host_irqs_delivered);
}

test "asTick integrates cleanly with RA8 core Tick vtable" {
    var sram: [256]u8 = @splat(0);
    var c6 = esp32c6.Esp32C6.init(&sram);
    try c6.sram.loadWords(esp32c6.map.sram_base, &.{ 0x0012_8293, 0xFFDFF06F }); // addi x5, x5, 1; j -4
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(esp32c6.map.sram_base);

    var cosim = CoSim.init(&cpu, &c6, ClockRatio.equal_1_1);
    const tick = cosim.asTick();
    // Guest is unused by tickAdapter; verify dueFn and tickFn work deterministically.
    try std.testing.expectEqual(@as(u64, 0), tick.cyclesToDue());
    c6.sys_enabled = true;
    c6.sys_irq_ena = true;
    c6.sys_cmp = 42;
    try std.testing.expectEqual(@as(u64, 42), tick.cyclesToDue());
    _ = cosim.advanceFromRa8(10);
    try std.testing.expectEqual(@as(u32, 5), cpu.readReg(5));
}

const DummyHost = struct {
    c6: *esp32c6.Esp32C6,
    sent: bool = false,
    got_irq: bool = false,
    reply: [8]u8 = @splat(0),
    reply_len: usize = 0,

    fn step(ctx: *anyopaque, budget: u32) anyerror!u32 {
        const self: *DummyHost = @ptrCast(@alignCast(ctx));
        if (!self.sent) {
            try self.c6.hostSendSpiFrame("Z");
            self.sent = true;
        }
        return budget;
    }

    fn onIrq(ctx: *anyopaque) void {
        const self: *DummyHost = @ptrCast(@alignCast(ctx));
        self.got_irq = true;
        self.reply_len = self.c6.hostReadFrame(&self.reply);
    }
};

test "CoSim budget and dueAdapter saturate without overflow under extreme ratios" {
    var sram: [64]u8 = @splat(0);
    var c6 = esp32c6.Esp32C6.init(&sram);
    var cpu: cpu_mod.Cpu = .{};
    cpu.reset(esp32c6.map.sram_base);

    // Extreme upscaling ratio: steps exceed maxInt(u32) -> clamped without panic.
    var fast = CoSim.init(&cpu, &c6, .{ .ra8_hz = 1, .rv32_hz = 10 });
    const budget = fast.computeRv32Budget(1_000_000_000);
    try std.testing.expectEqual(std.math.maxInt(u32), budget);
    try std.testing.expect(fast.accum > 0);

    // Extreme compare horizon: ra8_rem exceeds maxInt(u64) -> clamped without panic.
    var slow = CoSim.init(&cpu, &c6, .{ .ra8_hz = 10, .rv32_hz = 1 });
    c6.sys_enabled = true;
    c6.sys_irq_ena = true;
    c6.sys_cmp = std.math.maxInt(u64);
    try std.testing.expectEqual(std.math.maxInt(u64), slow.asTick().cyclesToDue());
}
