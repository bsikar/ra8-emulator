//! Sorted per-function instruction and cycle counts.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const profile = @import("ra8_session").profile;
const stack_profile = @import("ra8_session").stack.profile;
const stack_samples = @import("ra8_session").stack.samples;
const symbols = @import("ra8_session").symbols;
const Writer = @import("../report.zig").Writer;

pub fn write(out: Writer, io: std.Io, image: elf.Image, table: profile.Table, path: ?[]const u8, thread: ?u32) !void {
    try print(out, image, table);
    if (path) |destination| try writeFolded(io, image, table, destination, thread);
}

/// The folded rows into the file at `destination`, alone: a `--report
/// json` run writes the file and prints nothing (RA8EMU-1143).
/// `thread` keeps one RTOS thread's samples (RA8EMU-954); null keeps all.
pub fn writeFolded(io: std.Io, image: elf.Image, table: profile.Table, destination: []const u8, thread: ?u32) !void {
    const file = try std.Io.Dir.cwd().createFile(io, destination, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try folded(&writer.interface, image, table, thread);
    try writer.interface.flush();
}

pub fn print(out: Writer, image: elf.Image, table: profile.Table) !void {
    var rows: [profile.limits.functions]profile.Site = undefined;
    const ranked = table.ranked(&rows);
    const shown = @min(ranked.len, profile.limits.listed);
    for (ranked[0..shown]) |site| {
        const found = symbols.inside(image, site.address) orelse continue;
        try out.print(
            "profile: {s} {d} cycle(s), {d} instruction(s)\n",
            .{ found.name, site.cycles, site.instructions },
        );
    }
    if (table.missed != 0) try out.print(
        "profile: {d} instruction(s) outside sized functions or beyond table capacity\n",
        .{table.missed},
    );
    if (table.counters) |hw| try printCounters(out, hw);
}

/// Print hardware profiling counters (DMAC, NVIC IRQ latency, NPU, stack HWM)
/// in human-readable form.
pub fn printCounters(out: anytype, hw: profile.HardwareCounters) !void {
    try out.print(
        "profile: dma transfers={d}, stall_cycles={d}, bus_contention_cycles={d}\n",
        .{ hw.dma.dma_transfers, hw.dma.dma_stall_cycles, hw.dma.bus_contention_cycles },
    );
    const b = hw.irq_latency.buckets;
    try out.print(
        "profile: irq count={d}, max_latency_cycles={d}, " ++
            "buckets=[<8:{d}, 8..15:{d}, 16..31:{d}, 32..63:{d}, " ++
            "64..127:{d}, 128..255:{d}, 256..511:{d}, >=512:{d}]\n",
        .{
            hw.irq_latency.irq_count,
            hw.irq_latency.irq_max_latency_cycles,
            b[0],
            b[1],
            b[2],
            b[3],
            b[4],
            b[5],
            b[6],
            b[7],
        },
    );
    try out.print(
        "profile: npu active_cycles={d}, stall_cycles={d}\n",
        .{ hw.npu.npu_active_cycles, hw.npu.npu_stall_cycles },
    );
    try out.print(
        "profile: stack msp_lowest=0x{x:0>8}, msp_max_used_bytes={d}, " ++
            "psp_lowest=0x{x:0>8}, psp_max_used_bytes={d}\n",
        .{ hw.msp_lowest, hw.msp_max_used_bytes, hw.psp_lowest, hw.psp_max_used_bytes },
    );
}

/// Emit the profile table and hardware profiling counters as structured JSON.
pub fn writeJson(out: anytype, image: elf.Image, table: profile.Table) !void {
    var rows: [profile.limits.functions]profile.Site = undefined;
    const ranked = table.ranked(&rows);
    try out.writeAll("{\"functions\":[");
    var first = true;
    for (ranked) |site| {
        const found = symbols.inside(image, site.address) orelse continue;
        if (!first) try out.writeAll(",");
        first = false;
        try out.writeAll("{\"name\":");
        try writeJsonString(out, found.name);
        try out.print(
            ",\"address\":{d},\"cycles\":{d},\"instructions\":{d}}}",
            .{ site.address, site.cycles, site.instructions },
        );
    }
    try out.print("],\"missed\":{d}", .{table.missed});
    if (table.counters) |hw| {
        try out.writeAll(",\"hardware\":");
        try writeCountersJson(out, hw);
    } else {
        try out.writeAll(",\"hardware\":null");
    }
    try out.writeAll("}");
}

/// Emit hardware profiling counters (DMA, NVIC IRQ latency, NPU, stack HWM) as JSON.
pub fn writeCountersJson(out: anytype, hw: profile.HardwareCounters) !void {
    const b = hw.irq_latency.buckets;
    try out.print(
        "{{\"dma\":{{\"dma_transfers\":{d},\"dma_stall_cycles\":{d},\"bus_contention_cycles\":{d}}}," ++
            "\"irq_latency\":{{\"irq_count\":{d},\"irq_max_latency_cycles\":{d}," ++
            "\"buckets\":[{d},{d},{d},{d},{d},{d},{d},{d}]}}," ++
            "\"npu\":{{\"npu_active_cycles\":{d},\"npu_stall_cycles\":{d}}}," ++
            "\"stack\":{{\"msp_lowest_sp\":{d},\"msp_max_used_bytes\":{d}," ++
            "\"psp_lowest_sp\":{d},\"psp_max_used_bytes\":{d}}}}}",
        .{
            hw.dma.dma_transfers,
            hw.dma.dma_stall_cycles,
            hw.dma.bus_contention_cycles,
            hw.irq_latency.irq_count,
            hw.irq_latency.irq_max_latency_cycles,
            b[0],
            b[1],
            b[2],
            b[3],
            b[4],
            b[5],
            b[6],
            b[7],
            hw.npu.npu_active_cycles,
            hw.npu.npu_stall_cycles,
            hw.msp_lowest,
            hw.msp_max_used_bytes,
            hw.psp_lowest,
            hw.psp_max_used_bytes,
        },
    );
}

fn writeJsonString(out: anytype, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |ch| {
        switch (ch) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try out.print("\\u{x:0>4}", .{ch});
                } else {
                    try out.writeByte(ch);
                }
            },
        }
    }
    try out.writeByte('"');
}

/// Folded format accepts a single frame when the emulator has no call stack
/// source; consumers can still compare where total execution accumulated.
/// With sampled call stacks it writes those instead, each row rooted at its
/// core (`cpu0;outer;...;inner n`, RA8EMU-971).
/// `thread` filters sampled rows only: the function counts carry no thread.
pub fn folded(out: anytype, image: elf.Image, table: profile.Table, thread: ?u32) !void {
    if (table.samples) |store| if (store.count != 0) return sampled(
        out,
        .{ &image, if (table.second) |*found| found else &image },
        store,
        thread,
    );
    var rows: [profile.limits.functions]profile.Site = undefined;
    for (table.ranked(&rows)) |site| {
        const found = symbols.inside(image, site.address) orelse continue;
        try out.print("{s} {d}\n", .{ found.name, site.cycles });
    }
}

/// `images` name each core's rows: CPU0's, then CPU1's (RA8EMU-972).
fn sampled(out: anytype, images: [2]*const elf.Image, store: *const stack_samples.Store, thread: ?u32) !void {
    const allocator = std.heap.page_allocator;
    const scratch = try allocator.alloc(usize, store.count);
    defer allocator.free(scratch);
    for (0..2) |core| {
        var rows: std.Io.Writer.Allocating = .init(allocator);
        defer rows.deinit();
        try stack_samples.fold(
            store,
            .{ .core = @intCast(core), .thread = thread },
            stack_profile.names(images[core]),
            &rows.writer,
            scratch,
        );
        try named(out, allocator, @intCast(core), rows.written());
    }
}

const Row = struct {
    stack: []const u8,
    count: u64,

    fn before(_: void, lhs: Row, rhs: Row) bool {
        return std.mem.lessThan(u8, lhs.stack, rhs.stack);
    }
};

/// Stacks of different addresses in the same functions are one row: merge
/// them, in name order, so the same run always writes the same bytes.
fn named(out: anytype, allocator: std.mem.Allocator, core: u8, folded_rows: []const u8) !void {
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(allocator);
    var lines = std.mem.splitScalar(u8, folded_rows, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const gap = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        try list.append(
            allocator,
            .{ .stack = line[0..gap], .count = try std.fmt.parseInt(u64, line[gap + 1 ..], 10) },
        );
    }
    std.mem.sort(Row, list.items, {}, Row.before);
    var at: usize = 0;
    while (at < list.items.len) {
        var count: u64 = 0;
        var next = at;
        while (next < list.items.len and
            std.mem.eql(
                u8,
                list.items[next].stack,
                list.items[at].stack,
            )) : (next += 1)
        {
            count += list.items[next].count;
        }
        try out.print("cpu{d};{s} {d}\n", .{ core, list.items[at].stack, count });
        at = next;
    }
}

test "print surfaces human-readable DMA, IRQ latency, NPU, and stack HWM counters" {
    const table = profile.Table{ .image = .{ .bytes = &.{} }, .counters = sampleCounters() };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try print(&out.writer, table.image, table);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "dma transfers=5, stall_cycles=18, bus_contention_cycles=30") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "irq count=7, max_latency_cycles=640") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<8:2, 8..15:1, 16..31:0, 32..63:3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "npu active_cycles=1200, stall_cycles=85") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "msp_lowest=0x22001c00, msp_max_used_bytes=1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "psp_lowest=0x22002e00, psp_max_used_bytes=512") != null);
}

test "writeJson emits valid JSON with all hardware profiling counters" {
    const table = profile.Table{ .image = .{ .bytes = &.{} }, .missed = 4, .counters = sampleCounters() };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeJson(&out.writer, table.image, table);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 4), root_obj.get("missed").?.integer);
    const hw = root_obj.get("hardware").?.object;
    try std.testing.expectEqual(@as(i64, 5), hw.get("dma").?.object.get("dma_transfers").?.integer);
    try std.testing.expectEqual(@as(i64, 18), hw.get("dma").?.object.get("dma_stall_cycles").?.integer);
    try std.testing.expectEqual(@as(i64, 30), hw.get("dma").?.object.get("bus_contention_cycles").?.integer);
    const irq = hw.get("irq_latency").?.object;
    try std.testing.expectEqual(@as(i64, 7), irq.get("irq_count").?.integer);
    try std.testing.expectEqual(@as(i64, 640), irq.get("irq_max_latency_cycles").?.integer);
    try std.testing.expectEqual(@as(usize, 8), irq.get("buckets").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), irq.get("buckets").?.array.items[7].integer);
    try std.testing.expectEqual(@as(i64, 1200), hw.get("npu").?.object.get("npu_active_cycles").?.integer);
    try std.testing.expectEqual(@as(i64, 85), hw.get("npu").?.object.get("npu_stall_cycles").?.integer);
    const stk = hw.get("stack").?.object;
    try std.testing.expectEqual(@as(i64, 0x2200_1C00), stk.get("msp_lowest_sp").?.integer);
    try std.testing.expectEqual(@as(i64, 1024), stk.get("msp_max_used_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 0x2200_2E00), stk.get("psp_lowest_sp").?.integer);
    try std.testing.expectEqual(@as(i64, 512), stk.get("psp_max_used_bytes").?.integer);
}

fn sampleCounters() profile.HardwareCounters {
    return .{
        .dma = .{ .dma_transfers = 5, .dma_stall_cycles = 18, .bus_contention_cycles = 30 },
        .irq_latency = .{
            .buckets = .{ 2, 1, 0, 3, 0, 0, 0, 1 },
            .irq_count = 7,
            .irq_max_latency_cycles = 640,
        },
        .npu = .{ .npu_active_cycles = 1200, .npu_stall_cycles = 85 },
        .msp_lowest = 0x2200_1C00,
        .msp_max_used_bytes = 1024,
        .psp_lowest = 0x2200_2E00,
        .psp_max_used_bytes = 512,
    };
}

test "writeJsonString escapes quotes, backslashes, and control characters into valid JSON" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const sample = "fn_\"quoted\"\\path\n\x01";
    try writeJsonString(&out.writer, sample);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(sample, parsed.value.string);
}

test "named merges CRLF folded stack rows without failing parseInt" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try named(&out.writer, std.testing.allocator, 0, "main;foo 3\r\nmain;foo 2\r\n");
    try std.testing.expectEqualStrings("cpu0;main;foo 5\n", out.written());
}
