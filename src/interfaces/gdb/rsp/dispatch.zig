//! What a remote-protocol packet asks of the machine, answered as the
//! payload the stub sends back (framing is packet.zig's job).
const std = @import("std");

pub const console = @import("console.zig");
const core_view = @import("ra8_session").core_view;
const features = @import("features.zig");
const machine_mod = @import("ra8_chip").core.machine;
const memmap = @import("ra8_chip").core.memmap;
pub const memory_map = @import("memory_map.zig");
pub const monitor = @import("monitor.zig");
pub const multi_arch = @import("multi_arch.zig");
const packet = @import("packet.zig");
const points = @import("points.zig");
pub const poll = @import("poll.zig");
const ra8_session = @import("ra8_session");
pub const regs = @import("regs.zig");
pub const server = @import("server.zig");
const session_api = @import("ra8_session").api;
const stop_machine = @import("ra8_session").stop_machine;
const test_ram = @import("test_ram.zig");
pub const units = @import("units.zig");
pub const zig_run = @import("zig.zig");

pub const Error = error{NoSpace};

/// The 17 core registers in target.xml order.
pub const registers = regs.core_regs;

/// The largest packet the stub reads, in bytes, as qSupported tells gdb.
pub const packet_size: usize = 0x1000;

/// gdb's SIGTRAP: the machine stopped where the debugger asked it to.
pub const halted = "S05";

const supported = std.fmt.comptimePrint(
    "PacketSize={x};qXfer:features:read+;qXfer:memory-map:read+;QStartNoAckMode+;vContSupported+",
    .{packet_size},
);
const reverse_supported = supported ++ ";ReverseContinue+;ReverseStep+";
const xfer_features = "qXfer:features:read:";
const xfer_memory_map = "qXfer:memory-map:read:";
const memory_error = "E01";
const request_error = "E00";

pub const Dispatch = struct {
    machine: ?*stop_machine.Machine = null,
    zig: ?*zig_run.Target = null,
    view: ?core_view.View = null,
    session: ?*session_api.Session = null,
    core: session_api.Core = .cpu0,
    multi_arch: ?*multi_arch.MultiArch = null,

    /// The reply payload for `request`, written into `out`.
    pub fn answer(self: Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        if (request.len == 0) return out[0..0];
        if (self.multi_arch) |ma| {
            var arm = self;
            arm.multi_arch = null;
            return ma.answer(arm, request, out);
        }
        if (std.mem.startsWith(u8, request, "qSupported")) {
            return copy(out, if (self.supportsReverse()) reverse_supported else supported);
        }
        if (std.mem.eql(u8, request, "QStartNoAckMode")) return copy(out, "OK");
        if (self.zig) |live| return answerZig(live, request, out);
        if (std.mem.startsWith(u8, request, xfer_features)) {
            return features.readFor(self.coreInfo(), request[xfer_features.len..], out);
        }
        if (std.mem.startsWith(u8, request, xfer_memory_map)) {
            return self.readMemoryMap(request[xfer_memory_map.len..], out);
        }
        if (std.mem.startsWith(u8, request, "qRcmd")) {
            return monitor.answer(self.session, self.core, request, out);
        }
        if (std.mem.eql(u8, request, "qAttached")) return copy(out, "1");
        if (needsCore(request[0]) and self.view == null) return out[0..0];
        return self.answerPacket(request, out);
    }

    pub fn supportsReverse(self: Dispatch) bool {
        const live = self.zig orelse return false;
        if (live.transport) |plane| return plane.history != null;
        return live.session.history != null;
    }

    /// Target XML is queried once on attach; keep the wire register layout
    /// anchored to primary core CPU0 across dual-core thread switches.
    fn coreInfo(self: Dispatch) ?machine_mod.Core {
        return if (self.session) |s| s.coreInfo(.cpu0) else null;
    }

    fn readMemoryMap(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        const map = if (self.session) |s| s.machine_desc.memory else machine_mod.catalog.ra8p1.memory;
        return memory_map.read(map, args, out);
    }

    fn answerZig(live: *zig_run.Target, request: []const u8, out: []u8) Error![]const u8 {
        if (zig_run.handles(request)) return zig_run.answer(live, request, out);
        if (busyReply(live, request[0])) |err_code| return copy(out, err_code);
        const core = live.session.currentCore();
        const machine = live.session.machine(core) catch return copy(out, request_error);
        const view = live.session.view(core) catch return copy(out, request_error);
        const selected = Dispatch{ .machine = machine, .view = view, .session = live.session, .core = core };
        return selected.answer(request, out);
    }

    fn busyReply(live: *zig_run.Target, op: u8) ?[]const u8 {
        const plane = live.transport orelse return null;
        if (plane.busy() == null or !needsCore(op)) return null;
        return switch (op) {
            'm', 'M', 'X' => memory_error,
            else => request_error,
        };
    }

    fn answerPacket(self: Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        return switch (request[0]) {
            '?' => copy(out, halted),
            'g' => regs.readAll(self.coreInfo(), self.target(), out),
            'p' => regs.readOne(self.coreInfo(), self.target(), request[1..], out),
            'm' => self.memory(request[1..], out),
            'G' => regs.writeAll(self.coreInfo(), self.session, self.core, self.target(), request[1..], out),
            'P' => regs.writeOne(self.coreInfo(), self.session, self.core, self.target(), request[1..], out),
            'M' => self.store(request[1..], .hex, out),
            'X' => self.store(request[1..], .binary, out),
            'Z', 'z' => if (self.machine) |machine| points.answer(machine, request, out) else out[0..0],
            'H' => copy(out, "OK"),
            else => out[0..0],
        };
    }

    fn target(self: Dispatch) core_view.View {
        return self.view.?;
    }

    fn needsCore(kind: u8) bool {
        return switch (kind) {
            'g', 'p', 'm', 'G', 'P', 'M', 'X' => true,
            else => false,
        };
    }

    fn memory(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        const comma = std.mem.indexOfScalar(u8, args, ',') orelse return copy(out, request_error);
        const address = std.fmt.parseInt(u32, args[0..comma], 16) catch return copy(out, request_error);
        const length = std.fmt.parseInt(usize, args[comma + 1 ..], 16) catch return copy(out, request_error);
        if (length > out.len / 2) return error.NoSpace;
        var at: usize = 0;
        var chunk: [64]u8 = undefined;
        var done: usize = 0;
        while (done < length) {
            const take = @min(chunk.len, length - done);
            const where = address +% @as(u32, @intCast(done));
            self.target().read(where, chunk[0..take]) catch return copy(out, memory_error);
            for (chunk[0..take]) |byte| {
                try regs.hexByte(out, &at, byte);
            }
            done += take;
        }
        return out[0..at];
    }

    fn store(self: Dispatch, args: []const u8, form: Form, out: []u8) Error![]const u8 {
        const spec = parseStoreSpec(args, form) orelse return copy(out, request_error);
        var chunk: [64]u8 = undefined;
        var done: usize = 0;
        while (done < spec.length) {
            const take = @min(chunk.len, spec.length - done);
            const bytes = decodeChunk(form, spec.data, done, chunk[0..take]) orelse return copy(out, request_error);
            const where = spec.address +% @as(u32, @intCast(done));
            self.writeChunk(where, bytes) catch return copy(out, memory_error);
            done += take;
        }
        if (self.machine) |machine| units.forward(self.target(), machine, spec.address, spec.length);
        return copy(out, "OK");
    }

    fn writeChunk(self: Dispatch, where: u32, bytes: []const u8) !void {
        if (self.session) |s| return s.write(self.core, where, bytes);
        return self.target().write(where, bytes);
    }
};

const Form = enum { hex, binary };
const StoreSpec = struct { address: u32, length: usize, data: []const u8 };

fn parseStoreSpec(args: []const u8, form: Form) ?StoreSpec {
    const colon = std.mem.indexOfScalar(u8, args, ':') orelse return null;
    const head = args[0..colon];
    const data = args[colon + 1 ..];
    const comma = std.mem.indexOfScalar(u8, head, ',') orelse return null;
    const address = std.fmt.parseInt(u32, head[0..comma], 16) catch return null;
    const length = std.fmt.parseInt(usize, head[comma + 1 ..], 16) catch return null;
    const sent = if (form == .hex) data.len / 2 else data.len;
    if (sent != length or (form == .hex and data.len % 2 != 0)) return null;
    return .{ .address = address, .length = length, .data = data };
}

fn decodeChunk(form: Form, data: []const u8, done: usize, chunk: []u8) ?[]const u8 {
    return switch (form) {
        .binary => data[done..][0..chunk.len],
        .hex => std.fmt.hexToBytes(chunk, data[done * 2 ..][0 .. chunk.len * 2]) catch null,
    };
}

const copy = packet.copy;
const test_base: u32 = memmap.sram_base;

fn open(rig: *test_ram.Rig) !void {
    rig.wire();
    const core = rig.view();
    try core.write(test_base, &[_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02 });
    try core.setRegister(.r0, 0x1122_3344);
    try core.setRegister(.r12, 0xc);
    try core.setRegister(.sp, test_base + 0x1f00);
    try core.setRegister(.pc, test_base + 0x18);
}

test "the halt reason, qSupported, QStartNoAckMode, qXfer:memory-map, qRcmd, and qAttached" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try stub.answer("?", &out));
    try std.testing.expectEqualStrings(
        "PacketSize=1000;qXfer:features:read+;qXfer:memory-map:read+;QStartNoAckMode+;vContSupported+",
        try stub.answer("qSupported:multiprocess+;swbreak+", &out),
    );
    try std.testing.expectEqualStrings("OK", try stub.answer("QStartNoAckMode", &out));
    try std.testing.expectEqualStrings("1", try stub.answer("qAttached", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg0", &out));
    const mmap = try stub.answer("qXfer:memory-map:read::0,800", &out);
    try std.testing.expect(std.mem.indexOf(u8, mmap, "<memory-map>") != null);
    const help = try stub.answer("qRcmd,68656c70", &out);
    try std.testing.expect(help.len > 10);
}

test "an unknown request gets the empty reply" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try stub.answer("vMustReplyEmpty", &out));
    try std.testing.expectEqualStrings("", try stub.answer("", &out));
}

test "g includes core, system, FPU, and MVE registers in target.xml order" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [1024]u8 = undefined;
    const all = try stub.answer("g", &out);
    try std.testing.expectEqual(regs.gHexLen(null), all.len);
    try std.testing.expectEqualStrings("44332211", all[0..8]);
    try std.testing.expectEqualStrings("0c000000", all[12 * 8 .. 13 * 8]);
    try std.testing.expectEqualStrings("001f0022", all[13 * 8 .. 14 * 8]);
    try std.testing.expectEqualStrings("18000022", all[15 * 8 .. 16 * 8]);
}

test "p and P read and write core, system, FPU, and MVE registers" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("18000022", try stub.answer("pf", &out));
    try std.testing.expectEqualStrings("44332211", try stub.answer("p0", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("p50", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("pzz", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("P3=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try rig.view().register(.r3));
    try std.testing.expectEqualStrings("78563412", try stub.answer("p3", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P50=00000000", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P3=1234", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P3", &out));
}

test "G writes all registers from what g sent" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var read: [1024]u8 = undefined;
    var sent: [1024]u8 = undefined;
    const all = try stub.answer("g", &read);
    sent[0] = 'G';
    @memcpy(sent[1 .. all.len + 1], all);
    @memcpy(sent[1 .. 1 + 8], "efbeadde");
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer(sent[0 .. all.len + 1], &out));
    try std.testing.expectEqual(@as(u32, 0xdead_beef), try rig.view().register(.r0));
    try std.testing.expectEqual(test_base + 0x18, try rig.view().register(.pc));
    try std.testing.expectEqualStrings("E00", try stub.answer("G0011", &out));
}

test "m, M, X memory read/write and Z breakpoint dispatch" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("deadbeef0102", try stub.answer("m22000000,6", &out));
    try std.testing.expectEqualStrings("E01", try stub.answer("m90000000,4", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("m22000000", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("M22000000,2:cafe", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("X22000002,4:\x23\x24\x7d\x2a", &out));
    try std.testing.expectEqualStrings("cafe23247d2a", try stub.answer("m22000000,6", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("X22000000,0:", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("M22000000,4:cafe", &out));
    try std.testing.expectEqualStrings("E01", try stub.answer("M90000000,2:cafe", &out));
    var small: [8]u8 = undefined;
    try std.testing.expectError(error.NoSpace, stub.answer("m22000000,40", &small));
    const huge = if (@sizeOf(usize) == 8) "m22000000,8000000000000000" else "m22000000,80000000";
    try std.testing.expectError(error.NoSpace, stub.answer(huge, &out));
    try std.testing.expectEqualStrings("", try stub.answer("Z0,22000008,2", &out));
    var machine = ra8_session.stop_machine.Machine{};
    const with_m = Dispatch{ .view = rig.view(), .machine = &machine };
    try std.testing.expectEqualStrings("OK", try with_m.answer("Z0,22000008,2", &out));
    try std.testing.expect(machine.breaks.find(0x2200_0008) != null);
}
