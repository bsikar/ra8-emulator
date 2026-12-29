//! Drop-in board-layer contract self-test validator for external `CustomPart`
//! plugins (`ra8.board.custom_part_selftest`, RA8EMU-1522).
//!
//! External board authors call `validateBoardContract` (or the full session
//! validator `ra8.session.custom_part_selftest.validateSessionContract`) inside
//! `zig build test` to verify registry rules, `Mounted.unmount()` idempotence,
//! sink overflow bounds, unknown-control rejection, board snapshot round-trip
//! preservation of I2C/SPI/UART/PWM/ADC slots, and zero memory leaks.
const std = @import("std");

const Board = @import("board.zig").Board;
const board_snap = @import("snapshot/board.zig");
const custom_part = @import("custom_part.zig");
const gpt = @import("ra8_chip").periph.gpt;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const hooks = @import("custom_part_hooks.zig");
const Machine = @import("ra8_chip").core.machine.Machine;
const registry_mod = @import("registry.zig");
const reset_mod = @import("ra8_chip").periph.reset;
const snap_file = @import("ra8_snapshot").file;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("wiring.zig");

pub const CustomPart = custom_part.CustomPart;
pub const BoardRegistry = registry_mod.BoardRegistry;

pub const Error = error{
    RegistryMismatch,
    UnexpectedControlSuccess,
    TelemetryOverflowMismatch,
    FaultOverflowMismatch,
    BusSlotLost,
    PwmStateLost,
    AdcStateLost,
    CustomStateLost,
    UnmountNotIdempotent,
} || registry_mod.Error || std.mem.Allocator.Error;

pub const BusInventory = struct {
    riic_addrs: [48]u7 = @splat(0),
    riic_len: usize = 0,
    i3c_addrs: [16]u7 = @splat(0),
    i3c_len: usize = 0,
    spi_mask: u8 = 0,
    uart_mask: u16 = 0,

    fn pushRiic(self: *BusInventory, devices: anytype) void {
        for (devices) |entry| {
            const dev = entry orelse continue;
            if (self.riic_len < self.riic_addrs.len) {
                self.riic_addrs[self.riic_len] = dev.address;
                self.riic_len += 1;
            }
        }
    }

    fn pushI3c(self: *BusInventory, devices: anytype) void {
        for (devices) |entry| {
            const dev = entry orelse continue;
            if (self.i3c_len < self.i3c_addrs.len) {
                self.i3c_addrs[self.i3c_len] = dev.address;
                self.i3c_len += 1;
            }
        }
    }

    pub fn capture(board: *const Board) BusInventory {
        var inv: BusInventory = .{};
        inv.pushRiic(board.wire.controller.devices.devices);
        for (board.wire.controller.channel_devices) |reg| {
            inv.pushRiic(reg.devices);
        }
        inv.pushI3c(board.wire.touchline.devices.devices);
        for (board.spi.channels, 0..) |ch, idx| {
            if (ch.device != null) inv.spi_mask |= @as(u8, 1) << @intCast(idx);
        }
        for (board.serial.channels, 0..) |ch, idx| {
            if (ch.device != null) inv.uart_mask |= @as(u16, 1) << @intCast(idx);
        }
        return inv;
    }

    pub fn matches(self: BusInventory, other: BusInventory) bool {
        if (self.riic_len != other.riic_len or self.i3c_len != other.i3c_len) return false;
        if (self.spi_mask != other.spi_mask or self.uart_mask != other.uart_mask) return false;
        return std.mem.eql(u7, self.riic_addrs[0..self.riic_len], other.riic_addrs[0..other.riic_len]) and
            std.mem.eql(u7, self.i3c_addrs[0..self.i3c_len], other.i3c_addrs[0..other.i3c_len]);
    }
};

pub const BoardReport = struct {
    part_name: []const u8,
    base_mcu: []const u8,
    i2c_riic_count: usize,
    i2c_i3c_count: usize,
    spi_count: usize,
    uart_count: usize,
    telemetry_count: usize,
    fault_count: usize,
    snapshot_bytes: usize,
};

/// Run all board-layer contract checks on `part` using `allocator`.
pub fn validateBoardContract(allocator: std.mem.Allocator, part: *const CustomPart) !BoardReport {
    const base_machine = try validateRegistryRules(part);
    try validateSinkBounds();

    var store = try Store.initFor(null, base_machine.memory);
    defer store.deinit();

    var board = Board.init(allocator);
    defer board.deinit();
    board.machine = base_machine;
    board.part = base_machine.part;
    board.setCustomPart(allocator, part);

    const guest: Guest = .{ .store = &store };
    try wiring.attachBlocks(&board, guest);

    const initial_bus = BusInventory.capture(&board);
    try validateUnknownControlRejection(&board);

    const snap_bytes = try validateBoardSnapshotRoundTrip(allocator, &board, guest, initial_bus);
    board.requestReset(.software);
    const mounted = &board.custom_part.?;
    const telemetry_count = mounted.collectTelemetry().items().len;
    const fault_count = mounted.collectFaults().items().len;

    // Verify Mounted.unmount() is strictly idempotent (double-unmount + deinit).
    mounted.unmount();
    if (mounted.isMounted()) return Error.UnmountNotIdempotent;
    mounted.unmount();
    if (mounted.isMounted()) return Error.UnmountNotIdempotent;

    return .{
        .part_name = part.name,
        .base_mcu = part.base_mcu,
        .i2c_riic_count = initial_bus.riic_len,
        .i2c_i3c_count = initial_bus.i3c_len,
        .spi_count = @popCount(initial_bus.spi_mask),
        .uart_count = @popCount(initial_bus.uart_mask),
        .telemetry_count = telemetry_count,
        .fault_count = fault_count,
        .snapshot_bytes = snap_bytes,
    };
}

fn validateRegistryRules(part: *const CustomPart) !*const Machine {
    var reg = BoardRegistry.init();
    try reg.register(part);

    const resolved = reg.resolve(part.name) orelse return Error.RegistryMismatch;
    if (resolved != .custom or resolved.custom.part != part) return Error.RegistryMismatch;
    for (part.aliases) |alias| {
        if (reg.find(alias) != part) return Error.RegistryMismatch;
    }

    try expectRegisterError(&reg, part, registry_mod.Error.DuplicateName);
    const reserved_part: CustomPart = .{ .name = "ra8p1", .label = "Reserved", .vtable = part.vtable };
    try expectRegisterError(&reg, &reserved_part, registry_mod.Error.ReservedName);
    const empty_part: CustomPart = .{ .name = "", .label = "Empty", .vtable = part.vtable };
    try expectRegisterError(&reg, &empty_part, registry_mod.Error.InvalidName);
    const bad_mcu: CustomPart = .{
        .name = "selftest-bad-mcu",
        .label = "BadMcu",
        .base_mcu = "nonexistent-mcu",
        .vtable = part.vtable,
    };
    try expectRegisterError(&reg, &bad_mcu, registry_mod.Error.UnknownBaseMcu);

    return resolved.baseMachine();
}

fn expectRegisterError(reg: *BoardRegistry, part: *const CustomPart, expected: registry_mod.Error) Error!void {
    if (reg.register(part)) |_| {
        return Error.RegistryMismatch;
    } else |err| {
        if (err != expected) return Error.RegistryMismatch;
    }
}

fn validateSinkBounds() Error!void {
    var t_sink: custom_part.TelemetrySink = .{};
    for (0..custom_part.max_telemetry_entries + 5) |i| {
        t_sink.emit(.{ .subsystem = "selftest", .key = "k", .value = .{ .uint = i } });
    }
    if (t_sink.items().len != custom_part.max_telemetry_entries or t_sink.dropped != 5) {
        return Error.TelemetryOverflowMismatch;
    }

    var f_sink: custom_part.FaultSink = .{};
    for (0..custom_part.max_fault_entries + 5) |_| {
        f_sink.report(.{
            .code = "SELFTEST_OVERFLOW",
            .subsystem = "selftest",
            .severity = .warning,
            .message = "overflow probe",
        });
    }
    if (f_sink.items().len != custom_part.max_fault_entries or f_sink.dropped != 5) {
        return Error.FaultOverflowMismatch;
    }
}

fn validateUnknownControlRejection(board: *const Board) Error!void {
    const mounted = &board.custom_part.?;
    var out_buf: [64]u8 = undefined;
    if (mounted.control("__selftest_unknown_cmd__", "bad\x00arg", &out_buf)) |_| {
        return Error.UnexpectedControlSuccess;
    } else |err| {
        std.debug.assert(@errorName(err).len > 0);
    }
}

fn validateBoardSnapshotRoundTrip(
    allocator: std.mem.Allocator,
    board: *Board,
    guest: Guest,
    initial_bus: BusInventory,
) !usize {
    board.pwm.channels[10].period.live = 1000;
    board.pwm.channels[10].compares.a = 320;
    board.pwm.channels[10].cr |= gpt.control.cst;
    const expected_adc = try hooks.injectAdcMillivoltsOn(&board.adc, 3, 1650, 3300, 12);
    try board.tick(guest, 64);

    var snap: std.Io.Writer.Allocating = .init(allocator);
    defer snap.deinit();
    try snap_file.writeHeader(&snap.writer);
    try board_snap.save(board, &snap.writer);

    board.pwm.channels[10].period.live = 77;
    board.pwm.channels[10].compares.a = 1;
    try hooks.injectAdcCodeOn(&board.adc, 3, 12);
    try board.tick(guest, 128);

    try board_snap.load(board, snap.written());

    if (!initial_bus.matches(BusInventory.capture(board))) return Error.BusSlotLost;
    const restored_pwm = try hooks.readPwmChannel(&board.pwm, 10);
    if (!restored_pwm.running or restored_pwm.period != 1000 or restored_pwm.compare_a != 320) {
        return Error.PwmStateLost;
    }
    if ((try hooks.readAdcCodeOn(&board.adc, 3)) != expected_adc) return Error.AdcStateLost;

    var resaved: std.Io.Writer.Allocating = .init(allocator);
    defer resaved.deinit();
    try snap_file.writeHeader(&resaved.writer);
    try board_snap.save(board, &resaved.writer);
    if (!std.mem.eql(u8, snap.written(), resaved.written())) return Error.CustomStateLost;
    return snap.written().len;
}

test "validateBoardContract verifies stateful snapshot round-trip, resetFn, and fails closed without hooks" {
    const Good = struct {
        const State = struct {
            ticks: u32 = 0,
            resets: u32 = 0,
            last_source: ?reset_mod.Source = null,
        };
        fn i2cWrite(_: *anyopaque, _: u8) void {}
        fn i2cRead(_: *anyopaque, into: []u8) usize {
            if (into.len == 0) return 0;
            into[0] = 0x42;
            return 1;
        }
        fn i2cStop(_: *anyopaque) void {}
        fn spiXfer(_: *anyopaque, b: u8) u8 {
            return b;
        }
        fn mount(_: ?*anyopaque, alloc: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
            const p = try alloc.create(State);
            p.* = .{};
            try host.attachI2c(.riic, .{
                .address = 0x48,
                .context = p,
                .writeFn = i2cWrite,
                .readFn = i2cRead,
                .stopFn = i2cStop,
            });
            try host.attachSpi(0, .{ .context = p, .exchangeFn = spiXfer });
            return p;
        }
        fn unmount(inst: *anyopaque, alloc: std.mem.Allocator) void {
            const p: *State = @ptrCast(@alignCast(inst));
            alloc.destroy(p);
        }
        fn tick(inst: *anyopaque, _: *custom_part.TickHost) void {
            const p: *State = @ptrCast(@alignCast(inst));
            p.ticks +%= 1;
        }
        fn reset(inst: *anyopaque, source: reset_mod.Source) void {
            const p: *State = @ptrCast(@alignCast(inst));
            p.ticks = 0;
            p.resets +%= 1;
            p.last_source = source;
        }
        fn saveSnap(inst: *anyopaque, writer: *std.Io.Writer) anyerror!void {
            const p: *const State = @ptrCast(@alignCast(inst));
            try writer.writeInt(u32, p.ticks, .little);
            try writer.writeInt(u32, p.resets, .little);
        }
        fn loadSnap(inst: *anyopaque, bytes: []const u8) anyerror!void {
            if (bytes.len != 8) return error.BadValue;
            const p: *State = @ptrCast(@alignCast(inst));
            p.ticks = std.mem.readInt(u32, bytes[0..4], .little);
            p.resets = std.mem.readInt(u32, bytes[4..8], .little);
        }
        fn rejectControl(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) anyerror![]const u8 {
            return error.UnknownCommand;
        }
        fn badControl(_: *anyopaque, _: []const u8, _: []const u8, out: []u8) anyerror![]const u8 {
            return std.fmt.bufPrint(out, "ok", .{});
        }
    };

    const good_vt: custom_part.VTable = .{
        .mountFn = Good.mount,
        .unmountFn = Good.unmount,
        .tickFn = Good.tick,
        .resetFn = Good.reset,
        .saveSnapshotFn = Good.saveSnap,
        .loadSnapshotFn = Good.loadSnap,
        .controlFn = Good.rejectControl,
    };
    const good_part: CustomPart = .{
        .name = "selftest-good",
        .aliases = &.{"st-good"},
        .label = "SelfTest Good",
        .base_mcu = "ra8p1",
        .vtable = &good_vt,
    };
    const report = try validateBoardContract(std.testing.allocator, &good_part);
    try std.testing.expectEqual(@as(usize, 1), report.i2c_riic_count);
    try std.testing.expectEqual(@as(usize, 1), report.spi_count);
    try std.testing.expect(report.snapshot_bytes > 0);

    // A stateful CustomPart omitting snapshot hooks fails closed with UnsupportedAttachments.
    const no_snap_vt: custom_part.VTable = .{
        .mountFn = Good.mount,
        .unmountFn = Good.unmount,
        .controlFn = Good.rejectControl,
    };
    const no_snap_part: CustomPart = .{
        .name = "selftest-no-snap",
        .label = "SelfTest NoSnap",
        .base_mcu = "ra8p1",
        .vtable = &no_snap_vt,
    };
    try std.testing.expectError(
        error.UnsupportedAttachments,
        validateBoardContract(std.testing.allocator, &no_snap_part),
    );

    const bad_vt: custom_part.VTable = .{
        .mountFn = Good.mount,
        .unmountFn = Good.unmount,
        .saveSnapshotFn = Good.saveSnap,
        .loadSnapshotFn = Good.loadSnap,
        .controlFn = Good.badControl,
    };
    const bad_part: CustomPart = .{
        .name = "selftest-bad-ctl",
        .label = "SelfTest BadCtl",
        .base_mcu = "ra8p1",
        .vtable = &bad_vt,
    };
    try std.testing.expectError(Error.UnexpectedControlSuccess, validateBoardContract(std.testing.allocator, &bad_part));
}
