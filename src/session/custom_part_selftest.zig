//! Drop-in session-layer contract self-test validator with `history_frames = 240`
//! stepping and rewind/restore verification (`ra8.session.custom_part_selftest`,
//! RA8EMU-1522).
const std = @import("std");

const board_selftest = @import("ra8_board").custom_part_selftest;
const BoardRegistry = @import("ra8_board").registry.BoardRegistry;
const custom_part = @import("ra8_board").custom_part;
const gpt = @import("ra8_chip").periph.gpt;
const hooks = @import("ra8_board").custom_part_hooks;
const session_cp = @import("custom_part.zig");

const CustomPart = custom_part.CustomPart;

pub const SessionError = error{
    HistoryNotCaptured,
    BusSlotLostOnRestore,
    PwmStateLostOnRestore,
    AdcStateLostOnRestore,
    InvalidSessionInfoJson,
    InvalidFaultReportJson,
};

pub const SessionReport = struct {
    board: board_selftest.BoardReport,
    history_frames_captured: u32,
    restored_back: u32,
    session_info_json_bytes: usize,
    fault_report_json_bytes: usize,
};

/// Build a canonical minimal Thumb-2 ARM32 RA8P1 ELF (`b .` at `0x0200_0040`).
pub fn minimalArmElf() [256]u8 {
    var buf: [256]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 40, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 0x0200_0041, .little);
    std.mem.writeInt(u32, buf[28..32], 52, .little);
    std.mem.writeInt(u16, buf[40..42], 52, .little);
    std.mem.writeInt(u16, buf[42..44], 32, .little);
    std.mem.writeInt(u16, buf[44..46], 1, .little);
    std.mem.writeInt(u32, buf[52..56], 1, .little);
    std.mem.writeInt(u32, buf[56..60], 0x80, .little);
    std.mem.writeInt(u32, buf[60..64], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[64..68], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[68..72], 0x80, .little);
    std.mem.writeInt(u32, buf[72..76], 0x80, .little);
    std.mem.writeInt(u32, buf[76..80], 5, .little);
    std.mem.writeInt(u32, buf[0x80..0x84], 0x2201_0000, .little);
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0041, .little);
    std.mem.writeInt(u16, buf[0xC0..0xC2], 0xE7FE, .little);
    return buf;
}

/// Validate board contract + live `history_frames = 240` stepping, rewind/restore,
/// bus-slot preservation, JSON telemetry/fault formatting, and zero memory leaks.
pub fn validateSessionContract(
    allocator: std.mem.Allocator,
    io: std.Io,
    part: *const CustomPart,
    elf_bytes: ?[]const u8,
) !SessionReport {
    const board_report = try board_selftest.validateBoardContract(allocator, part);

    var reg = try BoardRegistry.fromSlice(&.{part});
    const default_elf = minimalArmElf();
    const elf = elf_bytes orelse &default_elf;

    var opened = try session_cp.openWithRegistry(
        allocator,
        io,
        .{ .elf_bytes = elf, .history_frames = 240 },
        &reg,
        part.name,
    );
    defer opened.deinit();

    const board = opened.board();
    const initial_bus = board_selftest.BusInventory.capture(board);

    board.pwm.channels[10].period.live = 1000;
    board.pwm.channels[10].compares.a = 450;
    board.pwm.channels[10].cr |= gpt.control.cst;
    const expected_adc = try hooks.injectAdcMillivoltsOn(&board.adc, 3, 1650, 3300, 12);

    _ = try opened.session().step(.cpu0);
    _ = try opened.session().step(.cpu0);
    _ = try opened.session().step(.cpu0);

    const frames = opened.history().len();
    if (frames < 2) return SessionError.HistoryNotCaptured;

    // Mutate PWM + ADC after capture, then rewind 1 frame via real History.restore(1).
    board.pwm.channels[10].period.live = 55;
    board.pwm.channels[10].compares.a = 2;
    try hooks.injectAdcCodeOn(&board.adc, 3, 9);

    try opened.history().restore(1);

    if (!initial_bus.matches(board_selftest.BusInventory.capture(board))) {
        return SessionError.BusSlotLostOnRestore;
    }
    const restored_pwm = try hooks.readPwmChannel(&board.pwm, 10);
    if (!restored_pwm.running or restored_pwm.period != 1000 or restored_pwm.compare_a != 450) {
        return SessionError.PwmStateLostOnRestore;
    }
    if ((try hooks.readAdcCodeOn(&board.adc, 3)) != expected_adc) {
        return SessionError.AdcStateLostOnRestore;
    }

    const sinfo = session_cp.sessionInfo(board);
    const frep = session_cp.faultReport(board);
    const info_len = try validateJsonPayload(allocator, &sinfo, true);
    const fault_len = try validateJsonPayload(allocator, &frep, false);

    return .{
        .board = board_report,
        .history_frames_captured = frames,
        .restored_back = 1,
        .session_info_json_bytes = info_len,
        .fault_report_json_bytes = fault_len,
    };
}

fn validateJsonPayload(allocator: std.mem.Allocator, payload: anytype, comptime is_session_info: bool) !usize {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    if (is_session_info) {
        try session_cp.writeSessionInfoJson(payload, &out.writer);
    } else {
        try session_cp.writeFaultReportJson(payload, &out.writer);
    }
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{}) catch {
        return if (is_session_info) SessionError.InvalidSessionInfoJson else SessionError.InvalidFaultReportJson;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return if (is_session_info) SessionError.InvalidSessionInfoJson else SessionError.InvalidFaultReportJson;
    }
    return out.written().len;
}

test "validateSessionContract verifies history_frames=240 stepping, rewind restore, and JSON" {
    const Probe = struct {
        fn i2cW(_: *anyopaque, _: u8) void {}
        fn i2cR(_: *anyopaque, into: []u8) usize {
            if (into.len == 0) return 0;
            into[0] = 0x77;
            return 1;
        }
        fn i2cS(_: *anyopaque) void {}
        fn uartF(_: *anyopaque, _: u8) []const u8 {
            return &.{};
        }
        fn mount(_: ?*anyopaque, alloc: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
            const state = try alloc.create(u32);
            state.* = 0;
            try host.attachI2c(.riic, .{
                .address = 0x68,
                .context = state,
                .writeFn = i2cW,
                .readFn = i2cR,
                .stopFn = i2cS,
            });
            try host.attachUart(5, .{ .context = state, .feedFn = uartF, .spi_only = false });
            return state;
        }
        fn unmount(inst: *anyopaque, alloc: std.mem.Allocator) void {
            const state: *u32 = @ptrCast(@alignCast(inst));
            alloc.destroy(state);
        }
        fn tick(inst: *anyopaque, _: *custom_part.TickHost) void {
            const state: *u32 = @ptrCast(@alignCast(inst));
            state.* +%= 1;
        }
        fn saveSnap(inst: *anyopaque, writer: *std.Io.Writer) anyerror!void {
            const state: *const u32 = @ptrCast(@alignCast(inst));
            try writer.writeInt(u32, state.*, .little);
        }
        fn loadSnap(inst: *anyopaque, bytes: []const u8) anyerror!void {
            if (bytes.len != 4) return error.BadValue;
            const state: *u32 = @ptrCast(@alignCast(inst));
            state.* = std.mem.readInt(u32, bytes[0..4], .little);
        }
        fn reject(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) anyerror![]const u8 {
            return error.UnknownCommand;
        }
    };
    const vt: custom_part.VTable = .{
        .mountFn = Probe.mount,
        .unmountFn = Probe.unmount,
        .tickFn = Probe.tick,
        .saveSnapshotFn = Probe.saveSnap,
        .loadSnapshotFn = Probe.loadSnap,
        .controlFn = Probe.reject,
    };
    const part: CustomPart = .{
        .name = "selftest-session",
        .aliases = &.{"st-sess"},
        .label = "SelfTest Session",
        .base_mcu = "ra8p1",
        .vtable = &vt,
    };
    const rep = try validateSessionContract(std.testing.allocator, std.testing.io, &part, null);
    try std.testing.expectEqual(@as(usize, 1), rep.board.i2c_riic_count);
    try std.testing.expect(rep.board.uart_count >= 1);
    try std.testing.expect(rep.history_frames_captured >= 2);
    try std.testing.expect(rep.session_info_json_bytes > 0);
    try std.testing.expect(rep.fault_report_json_bytes > 0);
}
