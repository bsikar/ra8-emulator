//! Session runtime snapshot tail (`session_runtime` section) and NV-MRAM rollback hook (RA8EMU-1595).
const std = @import("std");

const chip = @import("ra8_chip");
const run_file = @import("ra8_board").snapshot.run;

const fields = run_file.fields;
const file = run_file.file;

pub const NvMramPolicy = enum { keep_host, rollback_host, preserve_live };

pub const NvMramHook = struct {
    context: *anyopaque,
    policy: NvMramPolicy = .keep_host,
    syncFn: *const fn (*anyopaque, *const chip.periph.mram.Mram) anyerror!void,
};

pub const RuntimeTail = struct {
    mark: ?u64,
    bus_miss: u32,
    bus_tally: chip.periph.bus_fault.Tally,
};

pub fn write(writer: *std.Io.Writer, tail: RuntimeTail) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.write(&counter.writer, tail);
    try file.writeSectionHeader(writer, .session_runtime, counter.fullCount());
    try fields.write(writer, tail);
}

pub fn read(bytes: []const u8, expect_chunk: bool) !RuntimeTail {
    const runtime = try file.Reader.find(bytes, .session_runtime) orelse return error.Missing;
    var cursor: fields.Cursor = .{ .bytes = runtime.payload };
    const rt = try fields.read(RuntimeTail, &cursor);
    if (!cursor.done() or (rt.mark != null) != expect_chunk) return error.BadValue;
    return rt;
}

pub fn preserveNvMram(hook: ?NvMramHook, has_board: bool, live: *chip.periph.mram.Mram, staged: anytype) void {
    if (!has_board) return;
    const nv = hook orelse return;
    if (nv.policy != .preserve_live) return;
    if (staged.board) |*bs| std.mem.swap(chip.periph.mram.Mram, live, &bs.next.options);
}

pub fn syncNvMram(hook: ?NvMramHook, has_board: bool, live: *const chip.periph.mram.Mram) !void {
    if (!has_board) return;
    const nv = hook orelse return;
    if (nv.policy == .rollback_host) try nv.syncFn(nv.context, live);
}
