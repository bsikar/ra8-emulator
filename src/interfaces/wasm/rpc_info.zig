//! Session inspection replies (`list_cores`, `board_parts`, `metrics`) for the
//! wasm32-freestanding binary RPC backend (RA8EMU-1446).
const std = @import("std");

const api = @import("ra8_session").api;
const board_lib = @import("ra8_board");
const chip = @import("ra8_chip");
const device_metrics = @import("ra8_session").device_metrics;
const proto = @import("proto.zig");
const Runtime = @import("runtime.zig").Runtime;

const rpc = proto.rpc;

const core_flags = struct {
    const v8_1m: u8 = 1 << 0;
    const mve: u8 = 1 << 1;
    const lob: u8 = 1 << 2;
    const security: u8 = 1 << 3;
};

pub fn listCores(rt: *Runtime) rpc.Outcome(proto.CoreList) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const desc = sess.machine_desc;
    const need = proto.core_max_items * proto.core_item_bytes;
    if (rt.scratch.len < need) return .{ .err = proto.appCode(proto.app_codes.too_long) };
    const buf = rt.scratch[0..need];
    var written: usize = 0;
    inline for (.{
        .{ @as(u8, 0), chip.core.machine.Slot.cpu0, api.Core.cpu0 },
        .{ @as(u8, 1), chip.core.machine.Slot.cpu1, api.Core.cpu1 },
    }) |entry| {
        if (desc.core(entry[1])) |info| {
            putCoreItem(buf, written, entry[0], sess.hasCore(entry[2]), info);
            written += 1;
        }
    }
    return .{ .ok = .{
        .machine = desc.name,
        .count = @intCast(written),
        .bytes = buf[0 .. written * proto.core_item_bytes],
    } };
}

pub fn boardParts(rt: *Runtime) rpc.Outcome(proto.BoardParts) {
    const h = &(rt.harness orelse return .{ .err = proto.appCode(proto.app_codes.no_session) });
    const profile = h.boardProfile().*;
    var rest = rt.scratch;
    const panel = takeSlice(&rest, proto.BoardParts.max_len.panel);
    const led_names = takeSlice(&rest, proto.BoardParts.max_len.led_names);
    const led_colors = takeSlice(&rest, proto.BoardParts.max_len.led_colors);
    const switch_names = takeSlice(&rest, proto.BoardParts.max_len.switch_names);

    var colors: usize = 0;
    var names: usize = 0;
    for (chip.periph.gpio.leds) |led| {
        const entry = profile.ledAt(led.port, led.pin) orelse continue;
        if (led_colors.len - colors < 2 or !appendLine(led_names, &names, entry.label)) {
            return .{ .err = proto.appCode(proto.app_codes.too_long) };
        }
        led_colors[colors] = @truncate(entry.rgb565);
        led_colors[colors + 1] = @truncate(entry.rgb565 >> 8);
        colors += 2;
    }
    var switches: usize = 0;
    for (board_lib.switches.user) |one| {
        const entry = profile.switchAt(one.port, one.pin) orelse continue;
        if (!appendLine(switch_names, &switches, entry.label)) {
            return .{ .err = proto.appCode(proto.app_codes.too_long) };
        }
    }
    const stem: []const u8 = if (profile.panel) |glass| glass.name else "";
    const given = @min(stem.len, panel.len);
    @memcpy(panel[0..given], stem[0..given]);
    return .{ .ok = .{
        .panel = panel[0..given],
        .panel_width = if (profile.panel) |glass| glass.width else 0,
        .panel_height = if (profile.panel) |glass| glass.height else 0,
        .led_names = led_names[0..names],
        .led_colors = led_colors[0..colors],
        .switch_names = switch_names[0..switches],
    } };
}

pub fn metrics(rt: *Runtime) rpc.Outcome(proto.MetricsReport) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const snap0 = sess.deviceMetrics(.cpu0);
    const snap1 = sess.deviceMetrics(.cpu1);
    const c0 = sampleCore(&snap0, &rt.cpu0_window);
    const c1 = sampleCore(&snap1, &rt.cpu1_window);
    const dma = if (snap0.attached) snap0.dma else if (snap1.attached) snap1.dma else device_metrics.DmaMetrics{};
    const npu = if (snap0.attached) snap0.npu else if (snap1.attached) snap1.npu else device_metrics.NpuMetrics{};
    var irq: device_metrics.IrqLatency = .{};
    for ([_]*const device_metrics.Snapshot{ &snap0, &snap1 }) |snap| {
        if (!snap.attached) continue;
        irq.irq_count +|= snap.irq_latency.irq_count;
        irq.irq_max_latency_cycles = @max(irq.irq_max_latency_cycles, snap.irq_latency.irq_max_latency_cycles);
        for (&irq.buckets, snap.irq_latency.buckets) |*dst, src| {
            dst.* +|= src;
        }
    }
    return .{ .ok = .{
        .host_threads = 1,
        .cpu0_load_percent = c0.load_percent,
        .cpu0_pinned = c0.pinned,
        .cpu0_ram_used_bytes = c0.ram_used_bytes,
        .cpu0_ram_total_bytes = c0.ram_total_bytes,
        .cpu1_load_percent = c1.load_percent,
        .cpu1_pinned = c1.pinned,
        .cpu1_ram_used_bytes = c1.ram_used_bytes,
        .cpu1_ram_total_bytes = c1.ram_total_bytes,
        .dma_transfers = dma.dma_transfers,
        .dma_stall_cycles = dma.dma_stall_cycles,
        .bus_contention_cycles = dma.bus_contention_cycles,
        .irq_count = irq.irq_count,
        .irq_max_latency_cycles = irq.irq_max_latency_cycles,
        .irq_latency_bucket_0 = irq.buckets[0],
        .irq_latency_bucket_1 = irq.buckets[1],
        .irq_latency_bucket_2 = irq.buckets[2],
        .irq_latency_bucket_3 = irq.buckets[3],
        .irq_latency_bucket_4 = irq.buckets[4],
        .irq_latency_bucket_5 = irq.buckets[5],
        .irq_latency_bucket_6 = irq.buckets[6],
        .irq_latency_bucket_7 = irq.buckets[7],
        .npu_active_cycles = npu.npu_active_cycles,
        .npu_stall_cycles = npu.npu_stall_cycles,
        .cpu0_msp_lowest_sp = snap0.msp.lowest,
        .cpu0_msp_max_used_bytes = snap0.msp.max_used_bytes,
        .cpu0_psp_lowest_sp = snap0.psp.lowest,
        .cpu0_psp_max_used_bytes = snap0.psp.max_used_bytes,
        .cpu1_msp_lowest_sp = snap1.msp.lowest,
        .cpu1_msp_max_used_bytes = snap1.msp.max_used_bytes,
        .cpu1_psp_lowest_sp = snap1.psp.lowest,
        .cpu1_psp_max_used_bytes = snap1.psp.max_used_bytes,
    } };
}

const CoreSample = struct { load_percent: u8 = 0, pinned: u8 = 0, ram_used_bytes: u32 = 0, ram_total_bytes: u32 = 0 };

fn sampleCore(snap: *const device_metrics.Snapshot, window: *device_metrics.Window) CoreSample {
    if (!snap.attached) return .{};
    const was_primed = window.primed;
    const prev_active = window.active;
    const prev_idle = window.idle;
    const prev_epoch = window.epoch;
    window.sample(snap);
    const valid = was_primed and snap.epoch == prev_epoch and snap.active >= prev_active and snap.idle >= prev_idle;
    var load = window.percent;
    var pinned: u8 = if (window.pinned) 1 else 0;
    const total = @as(u128, snap.active) + snap.idle;
    if (!valid and total > 0) {
        load = @intCast(@as(u128, snap.active) * 100 / total);
        pinned = if (snap.active > 0 and snap.idle == 0) 1 else 0;
    }
    return .{
        .load_percent = load,
        .pinned = pinned,
        .ram_used_bytes = @intCast(@min(std.math.maxInt(u32), (snap.sram.pages +| snap.sdram.pages) *| 4096)),
        .ram_total_bytes = @intCast(@min(std.math.maxInt(u32), snap.sram.capacity +| snap.sdram.capacity)),
    };
}

fn putCoreItem(buf: []u8, index: usize, slot: u8, attached: bool, info: chip.core.machine.Core) void {
    const at = buf[index * proto.core_item_bytes ..][0..proto.core_item_bytes];
    var bits: u8 = 0;
    if (info.profile.v8_1m) bits |= core_flags.v8_1m;
    if (info.mve) bits |= core_flags.mve;
    if (info.profile.lob) bits |= core_flags.lob;
    if (info.security) bits |= core_flags.security;
    const len: u8 = @intCast(@min(info.name.len, proto.core_name_cap));
    at[0] = slot;
    at[1] = @intFromBool(attached);
    std.mem.writeInt(u32, at[2..6], info.cpuid, .little);
    at[6] = bits;
    at[7] = @backingInt(info.fpu);
    at[8] = info.systicks;
    at[9] = len;
    @memset(at[10 .. 10 + proto.core_name_cap], 0);
    @memcpy(at[10..][0..len], info.name[0..len]);
}

fn takeSlice(rest: *[]u8, room: usize) []u8 {
    const slice = rest.*[0..@min(room, rest.*.len)];
    rest.* = rest.*[slice.len..];
    return slice;
}

fn appendLine(lines: []u8, at: *usize, text: []const u8) bool {
    const sep: usize = if (at.* > 0) 1 else 0;
    if (at.* > lines.len or text.len > lines.len - at.* or sep > lines.len - at.* - text.len) return false;
    if (sep != 0) {
        lines[at.*] = '\n';
        at.* += 1;
    }
    @memcpy(lines[at.*..][0..text.len], text);
    at.* += text.len;
    return true;
}

test "putCoreItem packs 26-byte CoreItem wire layout cleanly" {
    var buf: [proto.core_item_bytes]u8 = @splat(0);
    const info = chip.core.machine.catalog.ra8d2.primary();
    putCoreItem(&buf, 0, 0, true, info);
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
    try std.testing.expectEqual(@as(u8, 1), buf[1]);
    try std.testing.expectEqual(info.cpuid, std.mem.readInt(u32, buf[2..6], .little));
    try std.testing.expect(buf[9] > 0);
}

test "appendLine rejects full buffers and cursor past capacity without overflow" {
    var buf: [5]u8 = @splat(0);
    var at: usize = 0;
    try std.testing.expect(appendLine(&buf, &at, "abc"));
    try std.testing.expect(!appendLine(&buf, &at, "de"));
    try std.testing.expect(appendLine(&buf, &at, "d"));
    try std.testing.expectEqualStrings("abc\nd", buf[0..at]);
    var huge_at: usize = std.math.maxInt(usize);
    try std.testing.expect(!appendLine(&buf, &huge_at, "x"));
}
