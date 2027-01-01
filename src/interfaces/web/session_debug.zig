//! Debugger stepping, register/stack/disassembly inspection, breakpoints, and
//! time-travel history operations for `WebSession` (`ra8.web.session_debug`,
//! RA8EMU-1731).
const std = @import("std");

const api = @import("ra8_session").api;
const disasm = @import("ra8_session").disasm;
const http = @import("http.zig");
const session_json = @import("session_json.zig");
const session_mod = @import("session.zig");

pub const WebSession = session_mod.WebSession;

fn toCore(slot: http.ElfSlot) api.Core {
    return if (slot == .cpu0) .cpu0 else .cpu1;
}

const core_regs = [_]api.Register{
    .r0,        .r1,        .r2,      .r3,
    .r4,        .r5,        .r6,      .r7,
    .r8,        .r9,        .r10,     .r11,
    .r12,       .sp,        .lr,      .pc,
    .xpsr,      .msp,       .psp,     .primask,
    .basepri,   .faultmask, .control, .fpscr,
    .msplim,    .psplim,
};

pub fn debugStateJsonAlloc(self: *WebSession, allocator: std.mem.Allocator, slot: http.ElfSlot) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    const pc = try sess.register(core, .pc);
    const sp = try sess.register(core, .sp);
    const lr = try sess.register(core, .lr);
    const xpsr = try sess.register(core, .xpsr);

    try w.print(
        "{{\"core\":\"{s}\",\"has_cpu1\":{},\"paused\":{},\"pc\":{d},\"sp\":{d},\"lr\":{d},\"xpsr\":{d},\"regs\":{{",
        .{ slot.label(), sess.hasCore(.cpu1), self.paused, pc, sp, lr, xpsr },
    );
    for (core_regs, 0..) |reg, idx| {
        if (idx > 0) try w.writeByte(',');
        const val = sess.register(core, reg) catch 0;
        try w.print("\"{s}\":{d}", .{ @tagName(reg), val });
    }
    try w.writeAll("},\"stack\":[");
    try writeStackWords(sess, core, sp, w);
    try w.writeAll("],\"breakpoints\":[");
    try writeBreakpoints(sess, core, w);
    try w.writeAll("],\"history\":");
    try writeHistoryJson(op.history(), w);
    try w.writeByte('}');
    return out.toOwnedSlice();
}

fn writeStackWords(sess: *api.Session, core: api.Core, sp: u32, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const aligned_sp = sp & ~@as(u32, 3);
    for (0..16) |i| {
        const addr = aligned_sp +% @as(u32, @intCast(i * 4));
        var raw: [4]u8 = @splat(0);
        sess.read(core, addr, &raw) catch break;
        const val = std.mem.readInt(u32, &raw, .little);
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"addr\":{d},\"val\":{d}}}", .{ addr, val });
    }
}

fn writeBreakpoints(sess: *api.Session, core: api.Core, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const machine = sess.machine(core) catch return;
    for (machine.breaks.entries(), 0..) |slot, idx| {
        if (idx > 0) try w.writeByte(',');
        try w.print("{{\"id\":{d},\"address\":{d},\"hits\":{d},\"enabled\":{}}}", .{
            slot.id, slot.point.address, slot.point.seen, slot.enabled,
        });
    }
}

fn writeHistoryJson(hist: *const api.History, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{{\"count\":{d},\"capacity\":{d},\"cursor\":{d},\"total_bytes\":{d},\"frames\":[", .{
        hist.len(), hist.capacity, hist.cursor, hist.totalBytes(),
    });
    const show = @min(hist.len(), 32);
    for (0..show) |i| {
        const back: u32 = @intCast(i);
        const f = hist.frame(back) catch break;
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"back\":{d},\"pc\":{d},\"tag\":{d},\"at_ns\":{d}}}", .{
            back, f.pc, f.tag, f.at_ns,
        });
    }
    try w.writeAll("]}");
}

pub fn debugDisasmJsonAlloc(
    self: *WebSession,
    allocator: std.mem.Allocator,
    slot: http.ElfSlot,
    addr_opt: ?u32,
    count: u16,
) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;

    const pc = try sess.register(core, .pc);
    const start = (addr_opt orelse (pc -| 8)) & ~@as(u32, 1);
    const view = try sess.view(core);
    var rows_buf: [disasm.max_rows]disasm.Row = undefined;
    const n: usize = @min(@as(usize, count), disasm.max_rows);
    _ = disasm.capture(view, null, start, rows_buf[0..n]) catch return error.InvalidArgument;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{{\"core\":\"{s}\",\"pc\":{d},\"start\":{d},\"rows\":[", .{ slot.label(), pc, start });
    for (rows_buf[0..n], 0..) |row, idx| {
        if (idx > 0) try w.writeByte(',');
        try w.print("{{\"addr\":{d},\"size\":{d},\"bytes\":\"", .{ row.address, row.size });
        for (row.bytes[0..@min(row.size, 4)]) |b| {
            try w.print("{x:0>2}", .{b});
        }
        try w.writeAll("\",\"text\":");
        try session_json.writeJsonEscaped(w, row.text.slice());
        try w.writeByte('}');
    }
    try w.writeAll("]}");
    return out.toOwnedSlice();
}

pub fn debugStepJsonAlloc(self: *WebSession, allocator: std.mem.Allocator, slot: http.ElfSlot, count: u32) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;

    self.paused = true;
    var ran: u32 = 0;
    var reason: []const u8 = "step";
    const limit = @min(@max(count, 1), 1024);
    for (0..limit) |_| {
        const ended = try sess.step(core);
        ran += 1;
        if (core == .cpu0) self.cpu0_started = true;
        switch (ended) {
            .count => {},
            .stop => |st| {
                if (st != .stepped) {
                    reason = @tagName(st);
                    break;
                }
            },
            .core => {
                reason = "fault";
                break;
            },
        }
    }
    const pc = try sess.register(core, .pc);
    const brd = op.board();
    self.syncSerialUnlocked();
    op.history().capture(pc, 1, brd.time.base.now()) catch |err| {
        std.log.debug("web step history capture skipped: {s}", .{@errorName(err)});
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print(
        "{{\"ok\":true,\"core\":\"{s}\",\"steps\":{d},\"pc\":{d},\"reason\":\"{s}\",\"paused\":true}}",
        .{ slot.label(), ran, pc, reason },
    );
    return out.toOwnedSlice();
}

pub fn debugBreakpointJsonAlloc(
    self: *WebSession,
    allocator: std.mem.Allocator,
    slot: http.ElfSlot,
    action: []const u8,
    addr_or_id: u32,
) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const core = toCore(slot);
    if (!sess.hasCore(core)) return error.InvalidArgument;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    if (std.mem.eql(u8, action, "add")) {
        const id = sess.setBreakpoint(core, .{ .address = addr_or_id & ~@as(u32, 1) }) catch {
            return error.InvalidArgument;
        };
        try out.writer.print("{{\"ok\":true,\"action\":\"add\",\"id\":{d},\"address\":{d}}}", .{
            id, addr_or_id & ~@as(u32, 1),
        });
    } else if (std.mem.eql(u8, action, "remove")) {
        sess.clearBreakpoint(core, addr_or_id) catch return error.InvalidArgument;
        try out.writer.print("{{\"ok\":true,\"action\":\"remove\",\"id\":{d}}}", .{addr_or_id});
    } else {
        return error.InvalidArgument;
    }
    return out.toOwnedSlice();
}

pub fn debugRewindJsonAlloc(self: *WebSession, allocator: std.mem.Allocator, action: []const u8, back: u32) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const sess = op.session();
    const hist = op.history();

    if (std.mem.eql(u8, action, "capture")) {
        const pc = try sess.register(.cpu0, .pc);
        hist.capture(pc, 0, op.board().time.base.now()) catch return error.InvalidArgument;
    } else if (std.mem.eql(u8, action, "back")) {
        self.paused = true;
        const target = if (hist.len() == 0) return error.InvalidArgument else @min(hist.cursor + 1, hist.len() - 1);
        hist.restore(target) catch return error.InvalidArgument;
    } else if (std.mem.eql(u8, action, "goto")) {
        self.paused = true;
        hist.restore(back) catch return error.InvalidArgument;
    } else {
        return error.InvalidArgument;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const pc = try sess.register(.cpu0, .pc);
    try out.writer.print("{{\"ok\":true,\"pc\":{d},\"paused\":{},\"history\":", .{ pc, self.paused });
    try writeHistoryJson(hist, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

test "session_debug compiles and links cleanly" {
    try std.testing.expectEqual(@as(usize, 26), core_regs.len);
}
