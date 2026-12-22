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
