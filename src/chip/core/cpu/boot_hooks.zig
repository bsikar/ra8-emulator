//! Board arming, snapshot boundary hooks, and run-end reporting for `boot.zig`.
const BoardBus = @import("board_bus.zig").BoardBus;
const boot = @import("boot.zig");
const cpu_mod = @import("cpu.zig");
const fault_status = @import("../../periph/fault/status.zig");
const mpu_check = @import("mpu_check.zig");
const stop_report = @import("stop_report.zig");
const Until = @import("../until.zig").Until;

pub fn armBoard(cpu: *cpu_mod.Cpu, b: *BoardBus, check: *mpu_check.Check, security: bool) void {
    b.periph.attachRetired(&cpu.retired);
    b.scs.attachFp(&cpu.fp, cpu.profile.fpu != .none or cpu.profile.mve);
    b.security = if (security) &cpu.banked else null;
    cpu.cut = b.scs.cut;
    if (b.scs.regions) |unit| {
        check.* = .{ .unit = unit, .unit_ns = b.scs.regions_ns, .state = &cpu.banked.current };
        b.armCheck(check);
        cpu.mpu = check;
    } else {
        cpu.mpu = null;
    }
}

pub fn loadSnapshot(cpu: *cpu_mod.Cpu, snapshot: ?boot.Snapshot, board: ?*BoardBus) !boot.Owed {
    var owed: boot.Owed = .{ .hold = if (snapshot) |hook| hook.saveFn != null else false };
    if (snapshot) |hook| {
        if (hook.loadFn) |load| {
            owed.in = try load(hook.context, cpu);
            BoardBus.syncBoundary(board);
        }
    }
    return owed;
}

pub fn closeSnapshot(cpu: *cpu_mod.Cpu, carried: u32, boundary: ?boot.Boundary, snapshot: ?boot.Snapshot) !void {
    if (snapshot) |hook| if (hook.saveFn) |save| try save(hook.context, cpu, carried);
    if (carried != 0) if (boundary) |edge| {
        try edge.closeFn(edge.context, carried);
        if (edge.saved) |saved| saved.next();
    };
}

pub fn finishReport(
    out: anytype,
    cpu: cpu_mod.Cpu,
    stopped: cpu_mod.Stop,
    ran: ?*u64,
    final: ?*boot.Regs,
    until: ?*Until,
    board: ?*BoardBus,
) !u8 {
    if (ran) |count| count.* = cpu.retired;
    if (final) |into| into.* = cpu.regs;
    const code = try stop_report.report(out, cpu, stopped);
    if (until) |wait| {
        if (wait.reached) {
            try out.print("stopped clean on the console line \"{s}\", pc 0x{X:0>8}\n", .{ wait.needle, cpu.regs.pc });
        }
    }
    if (board) |b| try fault_status.line(out, b.faults());
    return code;
}

test "boot_hooks armBoard wires retired counter, FP presence, security, cut latch, and MPU check" {
    var store = try TestStore.init(null);
    defer store.deinit();
    const guest: TestGuest = .{ .store = &store };
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var unit_mpu = test_mpu.Mpu.init();
    var cut: test_cut.Cut = .{};

    var board: BoardBus = .{
        .memory = TestGuestBus.of(&guest, false),
        .periph = &periph,
        .scs = .{ .regions = &unit_mpu, .cut = &cut },
    };
    var cpu: cpu_mod.Cpu = .{ .bus = board.view(), .profile = test_profile.Profile.m85 };
    var check: mpu_check.Check = undefined;

    armBoard(&cpu, &board, &check, true);
    try std.testing.expect(board.scs.fp == &cpu.fp);
    try std.testing.expect(board.scs.has_fpu);
    try std.testing.expect(board.security == &cpu.banked);
    try std.testing.expect(cpu.cut == &cut);
    try std.testing.expect(cpu.mpu == &check);

    // Re-arming without MPU regions clears stale cpu.mpu and disables security when false.
    board.scs.regions = null;
    cpu.profile = .{ .v8_1m = false, .mve = false, .lob = false, .fpu = .none };
    armBoard(&cpu, &board, &check, false);
    try std.testing.expect(board.scs.fp == null);
    try std.testing.expect(!board.scs.has_fpu);
    try std.testing.expect(board.security == null);
    try std.testing.expect(cpu.mpu == null);
}

test "boot_hooks loadSnapshot sets hold flag, loads owed carry, and syncs board" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);

    const none = try loadSnapshot(&cpu, null, null);
    try std.testing.expect(!none.hold);
    try std.testing.expectEqual(@as(u32, 0), none.in);

    var probe: SnapHookProbe = .{ .load_carry = 37 };
    const loaded = try loadSnapshot(&cpu, probe.snapshot(), null);
    try std.testing.expect(loaded.hold);
    try std.testing.expectEqual(@as(u32, 37), loaded.in);
    try std.testing.expectEqual(@as(u32, 1), probe.loads);
}

test "boot_hooks closeSnapshot saves carried state and only closes non-zero carried boundary" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);
    var snap_probe: SnapHookProbe = .{};
    var edge_probe: EdgeHookProbe = .{};
    var saved: test_scheduler.State = .{};

    // Zero carried invokes saveFn but does not close boundary.
    try closeSnapshot(&cpu, 0, edge_probe.boundary(&saved), snap_probe.snapshot());
    try std.testing.expectEqual(@as(u32, 1), snap_probe.saves);
    try std.testing.expectEqual(@as(u32, 0), snap_probe.saved_carry);
    try std.testing.expectEqual(@as(u32, 0), edge_probe.closes);
    try std.testing.expectEqual(@as(u64, 0), saved.at.r);

    // Non-zero carried saves and closes boundary, advancing scheduler round.
    try closeSnapshot(&cpu, 19, edge_probe.boundary(&saved), snap_probe.snapshot());
    try std.testing.expectEqual(@as(u32, 2), snap_probe.saves);
    try std.testing.expectEqual(@as(u32, 19), snap_probe.saved_carry);
    try std.testing.expectEqual(@as(u32, 1), edge_probe.closes);
    try std.testing.expectEqual(@as(u32, 19), edge_probe.last_charged);
    try std.testing.expectEqual(@as(u64, 1), saved.at.r);
}

test "boot_hooks finishReport records retired count, final regs, stop status, and until line" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);
    cpu.retired = 42;
    cpu.regs.pc = 0x2000_0104;

    var ran: u64 = 0;
    var final_regs: boot.Regs = undefined;
    var wait: Until = .{ .needle = "PASS", .seen = true, .reached = true };
    var out_buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&out_buf);

    const code = try finishReport(&out, cpu, .count, &ran, &final_regs, &wait, null);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqual(@as(u64, 42), ran);
    try std.testing.expectEqual(@as(u32, 0x2000_0104), final_regs.pc);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "ran 42 instructions clean") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "stopped clean on the console line \"PASS\"") != null);

    // Non-count stop returns exit code 1.
    var err_buf: [256]u8 = undefined;
    var err_out = std.Io.Writer.fixed(&err_buf);
    const err_code = try finishReport(&err_out, cpu, .{ .breakpoint = 0x2000_0104 }, null, null, null, null);
    try std.testing.expectEqual(@as(u8, 1), err_code);
    try std.testing.expect(std.mem.indexOf(u8, err_out.buffered(), "BKPT halted") != null);
}

const std = @import("std");

const test_cut = @import("systick_cut.zig");
const test_guest = @import("memory/guest/guest.zig");
const test_guest_bus = @import("memory/guest/bus.zig");
const test_mpu = @import("../../periph/mpu/mpu.zig");
const test_profile = @import("profile.zig");
const test_ram = @import("exception/test_ram.zig");
const test_registry = @import("../../periph/registry.zig");
const test_scheduler = @import("../scheduler/scheduler.zig");
const test_store = @import("memory/store.zig");

const TestGuest = test_guest.Guest;
const TestGuestBus = test_guest_bus.GuestBus;
const TestStore = test_store.Store;

const SnapHookProbe = struct {
    load_carry: u32 = 0,
    loads: u32 = 0,
    saves: u32 = 0,
    saved_carry: u32 = 0,

    fn snapshot(self: *SnapHookProbe) boot.Snapshot {
        return .{ .context = self, .loadFn = loadFn, .saveFn = saveFn };
    }

    fn loadFn(ctx: *anyopaque, _: *cpu_mod.Cpu) anyerror!u32 {
        const self: *SnapHookProbe = @ptrCast(@alignCast(ctx));
        self.loads += 1;
        return self.load_carry;
    }

    fn saveFn(ctx: *anyopaque, _: *const cpu_mod.Cpu, owed: u32) anyerror!void {
        const self: *SnapHookProbe = @ptrCast(@alignCast(ctx));
        self.saves += 1;
        self.saved_carry = owed;
    }
};

const EdgeHookProbe = struct {
    closes: u32 = 0,
    last_charged: u32 = 0,

    fn boundary(self: *EdgeHookProbe, saved: *test_scheduler.State) boot.Boundary {
        return .{ .context = self, .widthFn = widthFn, .closeFn = closeFn, .saved = saved };
    }

    fn widthFn(_: *anyopaque) u32 {
        return 4;
    }

    fn closeFn(ctx: *anyopaque, instructions: u32) anyerror!void {
        const self: *EdgeHookProbe = @ptrCast(@alignCast(ctx));
        self.closes += 1;
        self.last_charged = instructions;
    }
};
