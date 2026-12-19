//! The metrics request (0x012E, RA8EMU-1241): samples host and guest device telemetry.
const builtin = @import("builtin");
const std = @import("std");

const device_metrics = @import("ra8_session").device_metrics;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

pub const Outcome = rpc.Outcome(proto.MetricsReport);

var host_sampler: ra8_host.metrics.Sampler = .{};
var cpu0_window: device_metrics.Window = .{};
var cpu1_window: device_metrics.Window = .{};

const CoreMetrics = struct {
    load_percent: u8 = 0,
    pinned: u8 = 0,
    ram_used_bytes: u32 = 0,
    ram_total_bytes: u32 = 0,
};

const HostTelemetry = struct {
    cpu_percent: u32 = 0,
    rss_mb: u32 = 0,
    threads: u32 = 0,
};

pub fn sampleCore(snap: *const device_metrics.Snapshot, window: *device_metrics.Window) CoreMetrics {
    if (!snap.attached) return .{};
    const was_primed = window.primed;
    const prev_active = window.active;
    const prev_idle = window.idle;
    const prev_epoch = window.epoch;

    window.sample(snap);

    const valid = was_primed and snap.epoch == prev_epoch and snap.active >= prev_active and snap.idle >= prev_idle;
    var load = window.percent;
    var pinned: u8 = if (window.pinned) 1 else 0;
    const total_cycles = @as(u128, snap.active) + snap.idle;
    if (!valid and total_cycles > 0) {
        load = @intCast(@as(u128, snap.active) * 100 / total_cycles);
        pinned = if (snap.active > 0 and snap.idle == 0) 1 else 0;
    }

    const ram_used: u32 = @intCast(@min(std.math.maxInt(u32), (snap.sram.pages +| snap.sdram.pages) *| 4096));
    const ram_total: u32 = @intCast(@min(std.math.maxInt(u32), snap.sram.capacity +| snap.sdram.capacity));

    return .{
        .load_percent = load,
        .pinned = pinned,
        .ram_used_bytes = ram_used,
        .ram_total_bytes = ram_total,
    };
}

pub fn sampleHost(sampler: *const ra8_host.metrics.Sampler) HostTelemetry {
    const sample = sampler.current orelse return .{};
    const raw_cpu = sample.cpu_percent;
    const cpu: u32 = if (std.math.isNan(raw_cpu) or raw_cpu <= 0.0)
        0
    else if (std.math.isInf(raw_cpu) or raw_cpu >= @as(f64, @floatFromInt(std.math.maxInt(u32))))
        std.math.maxInt(u32)
    else
        @intFromFloat(raw_cpu);
    const rss: u32 = @intCast(@min(sample.rss / (1024 * 1024), std.math.maxInt(u32)));
    return .{
        .cpu_percent = cpu,
        .rss_mb = rss,
        .threads = sample.threads,
    };
}

fn mergeIrqLatency(
    snap0: *const device_metrics.Snapshot,
    snap1: *const device_metrics.Snapshot,
) device_metrics.IrqLatency {
    var out: device_metrics.IrqLatency = .{};
    for ([_]*const device_metrics.Snapshot{ snap0, snap1 }) |snap| {
        if (!snap.attached) continue;
        out.irq_count += snap.irq_latency.irq_count;
        out.irq_max_latency_cycles = @max(out.irq_max_latency_cycles, snap.irq_latency.irq_max_latency_cycles);
        for (&out.buckets, snap.irq_latency.buckets) |*dst, src| {
            dst.* += src;
        }
    }
    return out;
}

fn createReport(
    sampler: *const ra8_host.metrics.Sampler,
    snap0: *const device_metrics.Snapshot,
    w0: *device_metrics.Window,
    snap1: *const device_metrics.Snapshot,
    w1: *device_metrics.Window,
) proto.MetricsReport {
    const host = sampleHost(sampler);
    const c0 = sampleCore(snap0, w0);
    const c1 = sampleCore(snap1, w1);
    const dma = if (snap0.attached) snap0.dma else if (snap1.attached) snap1.dma else device_metrics.DmaMetrics{};
    const npu = if (snap0.attached) snap0.npu else if (snap1.attached) snap1.npu else device_metrics.NpuMetrics{};
    const irq = mergeIrqLatency(snap0, snap1);
    return .{
        .host_cpu_percent = host.cpu_percent,
        .host_rss_mb = host.rss_mb,
        .host_threads = host.threads,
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
        .cpu0_msp_lowest_sp = if (snap0.attached) snap0.msp.lowest else 0,
        .cpu0_msp_max_used_bytes = if (snap0.attached) snap0.msp.max_used_bytes else 0,
        .cpu0_psp_lowest_sp = if (snap0.attached) snap0.psp.lowest else 0,
        .cpu0_psp_max_used_bytes = if (snap0.attached) snap0.psp.max_used_bytes else 0,
        .cpu1_msp_lowest_sp = if (snap1.attached) snap1.msp.lowest else 0,
        .cpu1_msp_max_used_bytes = if (snap1.attached) snap1.msp.max_used_bytes else 0,
        .cpu1_psp_lowest_sp = if (snap1.attached) snap1.psp.lowest else 0,
        .cpu1_psp_max_used_bytes = if (snap1.attached) snap1.psp.max_used_bytes else 0,
    };
}

fn hostNow(context: *const handlers.Context) u64 {
    if (context.host_clock) |clock| return clock.nowFn(clock.context);
    if (context.wall) |wall| return wall.nowFn(wall.context);
    if (builtin.os.tag != .windows) {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) == 0) {
            return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
        }
    }
    return 0;
}

pub fn metrics(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    _ = args;
    const now_ns = hostNow(context);
    host_sampler.refresh(now_ns);
    const snap0 = context.session.?.deviceMetrics(.cpu0);
    const snap1 = context.session.?.deviceMetrics(.cpu1);
    const report = createReport(&host_sampler, &snap0, &cpu0_window, &snap1, &cpu1_window);
    return .{ .ok = report };
}

pub fn resetState() void {
    host_sampler = .{};
    cpu0_window = .{};
    cpu1_window = .{};
}

// --- tests ---

const server = session_server;
const host_metrics = ra8_host.metrics;

const image = "tests/fixtures/fpu/fp_basic.elf";

test "MetricsReport wire layout and codec roundtrip" {
    const report: proto.MetricsReport = .{
        .host_cpu_percent = 45,
        .host_rss_mb = 128,
        .host_threads = 16,
        .cpu0_load_percent = 82,
        .cpu0_pinned = 1,
        .cpu0_ram_used_bytes = 65536,
        .cpu0_ram_total_bytes = 2097152,
        .cpu1_load_percent = 15,
        .cpu1_pinned = 0,
        .cpu1_ram_used_bytes = 16384,
        .cpu1_ram_total_bytes = 2097152,
    };

    var buf: [256]u8 = undefined;
    const encoded = try proto.encode(proto.MetricsReport, report, &buf);
    try std.testing.expectEqual(proto.metrics_wire.metrics_report_bytes, encoded.len);

    const decoded = try proto.decode(proto.MetricsReport, encoded);
    try std.testing.expectEqual(report.host_cpu_percent, decoded.host_cpu_percent);
    try std.testing.expectEqual(report.host_rss_mb, decoded.host_rss_mb);
    try std.testing.expectEqual(report.host_threads, decoded.host_threads);
    try std.testing.expectEqual(report.cpu0_load_percent, decoded.cpu0_load_percent);
    try std.testing.expectEqual(report.cpu0_pinned, decoded.cpu0_pinned);
    try std.testing.expectEqual(report.cpu0_ram_used_bytes, decoded.cpu0_ram_used_bytes);
    try std.testing.expectEqual(report.cpu0_ram_total_bytes, decoded.cpu0_ram_total_bytes);
    try std.testing.expectEqual(report.cpu1_load_percent, decoded.cpu1_load_percent);
    try std.testing.expectEqual(report.cpu1_pinned, decoded.cpu1_pinned);
    try std.testing.expectEqual(report.cpu1_ram_used_bytes, decoded.cpu1_ram_used_bytes);
    try std.testing.expectEqual(report.cpu1_ram_total_bytes, decoded.cpu1_ram_total_bytes);
}

test "Method opcode metrics is 0x012E and present in route table" {
    try std.testing.expectEqual(@as(u16, 0x012E), @backingInt(proto.Method.metrics));

    var found = false;
    inline for (server.routes) |route| {
        if (route[0] == @backingInt(proto.Method.metrics)) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "sampleCore calculates unattached, load percent, pinned, and ram capacity" {
    var w0: device_metrics.Window = .{};
    const snap_unattached: device_metrics.Snapshot = .{ .attached = false };
    const m_unattached = @This().sampleCore(&snap_unattached, &w0);
    try std.testing.expectEqual(@as(u8, 0), m_unattached.load_percent);
    try std.testing.expectEqual(@as(u8, 0), m_unattached.pinned);
    try std.testing.expectEqual(@as(u32, 0), m_unattached.ram_used_bytes);
    try std.testing.expectEqual(@as(u32, 0), m_unattached.ram_total_bytes);

    var w1: device_metrics.Window = .{};
    const snap_attached: device_metrics.Snapshot = .{
        .attached = true,
        .active = 750,
        .idle = 250,
        .sram = .{ .pages = 10, .capacity = 2097152, .known = true },
        .sdram = .{ .pages = 2, .capacity = 1048576, .known = true },
    };
    const m_attached = @This().sampleCore(&snap_attached, &w1);
    try std.testing.expectEqual(@as(u8, 75), m_attached.load_percent);
    try std.testing.expectEqual(@as(u8, 0), m_attached.pinned);
    try std.testing.expectEqual(@as(u32, 12 * 4096), m_attached.ram_used_bytes);
    try std.testing.expectEqual(@as(u32, 2097152 + 1048576), m_attached.ram_total_bytes);

    var w2: device_metrics.Window = .{};
    const snap_pinned: device_metrics.Snapshot = .{
        .attached = true,
        .active = 1000,
        .idle = 0,
    };
    const m_pinned = @This().sampleCore(&snap_pinned, &w2);
    try std.testing.expectEqual(@as(u8, 100), m_pinned.load_percent);
    try std.testing.expectEqual(@as(u8, 1), m_pinned.pinned);
}

test "sampleHost handles recorded and unavailable telemetry" {
    var sampler: host_metrics.Sampler = .{};
    const raw: host_metrics.Raw = .{
        .cpu_ns = 500_000_000,
        .rss = 200 * 1024 * 1024,
        .threads = 14,
    };
    sampler.record(raw, 1_000_000_000);

    const raw2: host_metrics.Raw = .{
        .cpu_ns = 800_000_000,
        .rss = 220 * 1024 * 1024,
        .threads = 16,
    };
    sampler.record(raw2, 1_500_000_000);

    const host = @This().sampleHost(&sampler);
    try std.testing.expectEqual(@as(u32, 60), host.cpu_percent);
    try std.testing.expectEqual(@as(u32, 220), host.rss_mb);
    try std.testing.expectEqual(@as(u32, 16), host.threads);

    var empty_sampler: host_metrics.Sampler = .{};
    const empty_host = @This().sampleHost(&empty_sampler);
    try std.testing.expectEqual(@as(u32, 0), empty_host.cpu_percent);
    try std.testing.expectEqual(@as(u32, 0), empty_host.rss_mb);
    try std.testing.expectEqual(@as(u32, 0), empty_host.threads);
}

test "createReport synthesizes host and dual-core metrics" {
    var sampler: host_metrics.Sampler = .{};
    sampler.record(.{ .rss = 64 * 1024 * 1024, .threads = 6 }, 1_000_000);

    const s0: device_metrics.Snapshot = .{
        .attached = true,
        .active = 80,
        .idle = 20,
        .sram = .{ .pages = 8, .capacity = 1048576, .known = true },
    };
    const s1: device_metrics.Snapshot = .{
        .attached = true,
        .active = 50,
        .idle = 50,
        .sram = .{ .pages = 4, .capacity = 1048576, .known = true },
    };

    var w0: device_metrics.Window = .{};
    var w1: device_metrics.Window = .{};

    const report = createReport(&sampler, &s0, &w0, &s1, &w1);
    try std.testing.expectEqual(@as(u32, 64), report.host_rss_mb);
    try std.testing.expectEqual(@as(u32, 6), report.host_threads);
    try std.testing.expectEqual(@as(u8, 80), report.cpu0_load_percent);
    try std.testing.expectEqual(@as(u8, 50), report.cpu1_load_percent);
    try std.testing.expectEqual(@as(u32, 8 * 4096), report.cpu0_ram_used_bytes);
    try std.testing.expectEqual(@as(u32, 4 * 4096), report.cpu1_ram_used_bytes);
}

test "metrics RPC handler responds successfully on session harness" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();

    var scratch: [256]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };

    @This().resetState();
    const outcome = @This().metrics(&context, .{ .core = .cpu0 });
    const report = switch (outcome) {
        .ok => |r| r,
        .err => return error.TestUnexpectedResult,
    };

    try std.testing.expect(report.cpu0_ram_total_bytes > 0);
    _ = report.host_cpu_percent;
    _ = report.host_rss_mb;
    _ = report.host_threads;
}

test "MetricsReport boundary values wire roundtrip and exact 184 bytes size" {
    const boundary_report: proto.MetricsReport = .{
        .host_cpu_percent = std.math.maxInt(u32),
        .host_rss_mb = 4096,
        .host_threads = 1024,
        .cpu0_load_percent = 100,
        .cpu0_pinned = 1,
        .cpu0_ram_used_bytes = 4 * 1024 * 1024 * 1024 - 1,
        .cpu0_ram_total_bytes = std.math.maxInt(u32),
        .cpu1_load_percent = 100,
        .cpu1_pinned = 1,
        .cpu1_ram_used_bytes = 4 * 1024 * 1024 * 1024 - 1,
        .cpu1_ram_total_bytes = std.math.maxInt(u32),
    };

    var buf: [256]u8 = undefined;
    const encoded = try proto.encode(proto.MetricsReport, boundary_report, &buf);
    try std.testing.expectEqual(proto.metrics_wire.metrics_report_bytes, encoded.len);

    const decoded = try proto.decode(proto.MetricsReport, encoded);
    try std.testing.expectEqual(boundary_report.host_cpu_percent, decoded.host_cpu_percent);
    try std.testing.expectEqual(boundary_report.host_rss_mb, decoded.host_rss_mb);
    try std.testing.expectEqual(boundary_report.host_threads, decoded.host_threads);
    try std.testing.expectEqual(boundary_report.cpu0_load_percent, decoded.cpu0_load_percent);
    try std.testing.expectEqual(boundary_report.cpu0_pinned, decoded.cpu0_pinned);
    try std.testing.expectEqual(boundary_report.cpu0_ram_used_bytes, decoded.cpu0_ram_used_bytes);
    try std.testing.expectEqual(boundary_report.cpu0_ram_total_bytes, decoded.cpu0_ram_total_bytes);
    try std.testing.expectEqual(boundary_report.cpu1_load_percent, decoded.cpu1_load_percent);
    try std.testing.expectEqual(boundary_report.cpu1_pinned, decoded.cpu1_pinned);
    try std.testing.expectEqual(boundary_report.cpu1_ram_used_bytes, decoded.cpu1_ram_used_bytes);
    try std.testing.expectEqual(boundary_report.cpu1_ram_total_bytes, decoded.cpu1_ram_total_bytes);

    const zero_report: proto.MetricsReport = .{};
    const zero_encoded = try proto.encode(proto.MetricsReport, zero_report, &buf);
    try std.testing.expectEqual(proto.metrics_wire.metrics_report_bytes, zero_encoded.len);
    for (zero_encoded) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    const zero_decoded = try proto.decode(proto.MetricsReport, zero_encoded);
    try std.testing.expectEqual(@as(u32, 0), zero_decoded.host_cpu_percent);
    try std.testing.expectEqual(@as(u32, 0), zero_decoded.cpu0_ram_total_bytes);
}

test "MetricsReport codec strictly rejects under-read and over-read" {
    const valid: proto.MetricsReport = .{ .host_cpu_percent = 50, .cpu0_load_percent = 25 };
    var buf: [256]u8 = undefined;
    const encoded = try proto.encode(proto.MetricsReport, valid, &buf);
    try std.testing.expectEqual(proto.metrics_wire.metrics_report_bytes, encoded.len);

    const wire_len = proto.metrics_wire.metrics_report_bytes;
    // Under-reads must fail with Truncated
    try std.testing.expectError(error.Truncated, proto.decode(proto.MetricsReport, encoded[0..0]));
    try std.testing.expectError(error.Truncated, proto.decode(proto.MetricsReport, encoded[0..1]));
    try std.testing.expectError(error.Truncated, proto.decode(proto.MetricsReport, encoded[0..32]));
    try std.testing.expectError(error.Truncated, proto.decode(proto.MetricsReport, encoded[0 .. wire_len - 1]));

    // Over-reads must fail with Trailing
    var over_buf: [200]u8 = undefined;
    @memcpy(over_buf[0..wire_len], encoded);
    @memset(over_buf[wire_len..200], 0xFF);
    try std.testing.expectError(error.Trailing, proto.decode(proto.MetricsReport, over_buf[0 .. wire_len + 1]));
    try std.testing.expectError(error.Trailing, proto.decode(proto.MetricsReport, over_buf[0 .. wire_len + 8]));
    try std.testing.expectError(error.Trailing, proto.decode(proto.MetricsReport, over_buf[0..200]));

    // Exact length must succeed
    const ok = try proto.decode(proto.MetricsReport, encoded[0..wire_len]);
    try std.testing.expectEqual(@as(u32, 50), ok.host_cpu_percent);
    try std.testing.expectEqual(@as(u8, 25), ok.cpu0_load_percent);
}

test "rapid repeated RPC queries stress test (10,000 iterations)" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();

    var scratch: [256]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    @This().resetState();

    var encode_buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < 10000) : (i += 1) {
        const outcome = @This().metrics(&context, .{ .core = .cpu0 });
        const report = switch (outcome) {
            .ok => |r| r,
            .err => return error.TestUnexpectedResult,
        };
        const wire_slice = try proto.encode(proto.MetricsReport, report, &encode_buf);
        try std.testing.expectEqual(proto.metrics_wire.metrics_report_bytes, wire_slice.len);
        const decoded = try proto.decode(proto.MetricsReport, wire_slice);
        try std.testing.expectEqual(report.cpu0_ram_total_bytes, decoded.cpu0_ram_total_bytes);
    }
}

test "sampleCore stress: boundary load, zero active/idle, pinned transitions, and RAM clamping" {
    var w: device_metrics.Window = .{};

    // Both active and idle 0
    const zero_snap: device_metrics.Snapshot = .{ .attached = true, .active = 0, .idle = 0 };
    const zero_metrics = @This().sampleCore(&zero_snap, &w);
    try std.testing.expectEqual(@as(u8, 0), zero_metrics.load_percent);
    try std.testing.expectEqual(@as(u8, 0), zero_metrics.pinned);

    // 100% active, 0 idle -> pinned
    const pinned_snap: device_metrics.Snapshot = .{ .attached = true, .active = 10_000, .idle = 0 };
    const pinned_metrics = @This().sampleCore(&pinned_snap, &w);
    try std.testing.expectEqual(@as(u8, 100), pinned_metrics.load_percent);
    try std.testing.expectEqual(@as(u8, 1), pinned_metrics.pinned);

    // Large RAM pages and capacity clamping (within usize without overflow)
    const large_ram_snap: device_metrics.Snapshot = .{
        .attached = true,
        .active = 500,
        .idle = 500,
        .sram = .{ .pages = 1_000_000, .capacity = 2 * 1024 * 1024 * 1024, .known = true },
        .sdram = .{ .pages = 1_000_000, .capacity = 3 * 1024 * 1024 * 1024, .known = true },
    };
    var w2: device_metrics.Window = .{};
    const large_metrics = @This().sampleCore(&large_ram_snap, &w2);
    try std.testing.expectEqual(std.math.maxInt(u32), large_metrics.ram_used_bytes);
    try std.testing.expectEqual(std.math.maxInt(u32), large_metrics.ram_total_bytes);
}

test "sampleCore ram_used calculation must saturate without integer overflow" {
    var w: device_metrics.Window = .{};
    const huge_pages_snap: device_metrics.Snapshot = .{
        .attached = true,
        .active = 100,
        .idle = 100,
        .sram = .{ .pages = std.math.maxInt(usize) / 2, .capacity = 1024, .known = true },
        .sdram = .{ .pages = 10, .capacity = 1024, .known = true },
    };
    const res = @This().sampleCore(&huge_pages_snap, &w);
    try std.testing.expectEqual(std.math.maxInt(u32), res.ram_used_bytes);
}

test "sampleCore capacity sum must saturate without integer overflow" {
    var w: device_metrics.Window = .{};
    const huge_ram_snap: device_metrics.Snapshot = .{
        .attached = true,
        .active = 100,
        .idle = 100,
        .sram = .{ .pages = 10, .capacity = std.math.maxInt(usize), .known = true },
        .sdram = .{ .pages = 10, .capacity = 1, .known = true },
    };
    const res = @This().sampleCore(&huge_ram_snap, &w);
    try std.testing.expectEqual(std.math.maxInt(u32), res.ram_total_bytes);
}

test "sampleCore active + idle sum must not overflow u64" {
    var w: device_metrics.Window = .{};
    const overflow_cycles_snap: device_metrics.Snapshot = .{
        .attached = true,
        .epoch = 1,
        .active = std.math.maxInt(u64),
        .idle = 100,
    };
    const res = @This().sampleCore(&overflow_cycles_snap, &w);
    try std.testing.expect(res.load_percent <= 100);
}

test "sampleHost float conversion must not panic on out of bounds floats" {
    var sampler: host_metrics.Sampler = .{};
    sampler.current = .{ .cpu_percent = std.math.nan(f64), .rss = 1024, .threads = 2 };
    const host_nan = @This().sampleHost(&sampler);
    try std.testing.expectEqual(@as(u32, 0), host_nan.cpu_percent);

    sampler.current = .{ .cpu_percent = -50.0, .rss = 1024, .threads = 2 };
    try std.testing.expectEqual(@as(u32, 0), @This().sampleHost(&sampler).cpu_percent);

    sampler.current = .{ .cpu_percent = -std.math.inf(f64), .rss = 1024, .threads = 2 };
    try std.testing.expectEqual(@as(u32, 0), @This().sampleHost(&sampler).cpu_percent);

    sampler.current = .{ .cpu_percent = std.math.inf(f64), .rss = 1024, .threads = 2 };
    try std.testing.expectEqual(std.math.maxInt(u32), @This().sampleHost(&sampler).cpu_percent);

    sampler.current = .{ .cpu_percent = 1e25, .rss = 1024, .threads = 2 };
    const res = @This().sampleHost(&sampler);
    try std.testing.expectEqual(std.math.maxInt(u32), res.cpu_percent);
}

test "sampleHost stress: boundary CPU percent, 4GB RSS, and 1024 threads" {
    var sampler: host_metrics.Sampler = .{};
    sampler.record(.{
        .cpu_ns = 800_000_000,
        .rss = 4 * 1024 * 1024 * 1024,
        .threads = 1024,
    }, 1_000_000_000);

    sampler.record(.{
        .cpu_ns = 4_800_000_000,
        .rss = 4 * 1024 * 1024 * 1024,
        .threads = 1024,
    }, 1_500_000_000);

    const host = @This().sampleHost(&sampler);
    // 4s cpu in 0.5s wall time across 8 cores = 800%
    try std.testing.expectEqual(@as(u32, 800), host.cpu_percent);
    try std.testing.expectEqual(@as(u32, 4096), host.rss_mb);
    try std.testing.expectEqual(@as(u32, 1024), host.threads);
}

test "MetricsReport hardware profiling fields encode at exact byte offsets and round-trip" {
    var sampler: host_metrics.Sampler = .{};
    var s0: device_metrics.Snapshot = .{
        .attached = true,
        .active = 90,
        .idle = 10,
        .dma = .{ .dma_transfers = 11, .dma_stall_cycles = 22, .bus_contention_cycles = 33 },
        .npu = .{ .npu_active_cycles = 440, .npu_stall_cycles = 55 },
        .msp = .{ .lowest = 0x2200_1800, .max_used_bytes = 2048 },
        .psp = .{ .lowest = 0x2200_2A00, .max_used_bytes = 512 },
    };
    s0.irq_latency = .{
        .buckets = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
        .irq_count = 36,
        .irq_max_latency_cycles = 777,
    };
    var s1: device_metrics.Snapshot = .{
        .attached = true,
        .active = 20,
        .idle = 80,
        .msp = .{ .lowest = 0x2200_3800, .max_used_bytes = 256 },
        .psp = .{ .lowest = 0x2200_4400, .max_used_bytes = 128 },
    };
    s1.irq_latency = .{
        .buckets = .{ 10, 0, 0, 0, 0, 0, 0, 1 },
        .irq_count = 11,
        .irq_max_latency_cycles = 900,
    };
    var w0: device_metrics.Window = .{};
    var w1: device_metrics.Window = .{};

    const report = createReport(&sampler, &s0, &w0, &s1, &w1);
    var buf: [256]u8 = undefined;
    const encoded = try proto.encode(proto.MetricsReport, report, &buf);
    try std.testing.expectEqual(@as(usize, 184), encoded.len);

    try std.testing.expectEqual(@as(u64, 11), std.mem.readInt(u64, encoded[32..40], .little));
    try std.testing.expectEqual(@as(u64, 22), std.mem.readInt(u64, encoded[40..48], .little));
    try std.testing.expectEqual(@as(u64, 33), std.mem.readInt(u64, encoded[48..56], .little));
    try std.testing.expectEqual(@as(u64, 47), std.mem.readInt(u64, encoded[56..64], .little));
    try std.testing.expectEqual(@as(u64, 900), std.mem.readInt(u64, encoded[64..72], .little));
    try std.testing.expectEqual(@as(u64, 11), std.mem.readInt(u64, encoded[72..80], .little));
    try std.testing.expectEqual(@as(u64, 9), std.mem.readInt(u64, encoded[128..136], .little));
    try std.testing.expectEqual(@as(u64, 440), std.mem.readInt(u64, encoded[136..144], .little));
    try std.testing.expectEqual(@as(u64, 55), std.mem.readInt(u64, encoded[144..152], .little));
    try std.testing.expectEqual(@as(u32, 0x2200_1800), std.mem.readInt(u32, encoded[152..156], .little));
    try std.testing.expectEqual(@as(u32, 2048), std.mem.readInt(u32, encoded[156..160], .little));
    try std.testing.expectEqual(@as(u32, 0x2200_2A00), std.mem.readInt(u32, encoded[160..164], .little));
    try std.testing.expectEqual(@as(u32, 512), std.mem.readInt(u32, encoded[164..168], .little));
    try std.testing.expectEqual(@as(u32, 0x2200_3800), std.mem.readInt(u32, encoded[168..172], .little));
    try std.testing.expectEqual(@as(u32, 256), std.mem.readInt(u32, encoded[172..176], .little));
    try std.testing.expectEqual(@as(u32, 0x2200_4400), std.mem.readInt(u32, encoded[176..180], .little));
    try std.testing.expectEqual(@as(u32, 128), std.mem.readInt(u32, encoded[180..184], .little));

    const decoded = try proto.decode(proto.MetricsReport, encoded);
    try std.testing.expectEqualDeep(report, decoded);
}
