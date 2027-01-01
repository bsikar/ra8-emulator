//! What a remote-protocol packet asks of the machine, answered as the
//! payload the stub sends back (framing is rsp_packet.zig's job).
//!
//! The halt reason, what the stub supports, the target description, and
//! reads and writes of registers and memory: `g`/`G` all registers, `p`/`P`
//! one, `m`/`M` memory as hex and `X` memory as binary. With a stop
//! machine attached, `Z`/`z` set and clear breaks and watches
//! (rsp_points.zig); without one they are not supported. With a Zig
//! session attached, `c`, `s`, `vCont` and the thread requests resume and
//! select cores through it, and `bc`/`bs` run it backwards through the
//! recorded window (rsp_zig.zig, RA8EMU-1170).
//! A request it does not know gets the empty reply, which is how the
//! protocol says "not supported" and lets gdb fall back.
const std = @import("std");

const Cortex = @import("ra8_chip").core.cpu.cortex.Cortex;
const features = @import("features.zig");
const memmap = @import("ra8_chip").core.memmap;
pub const multi_arch = @import("multi_arch.zig");
const packet = @import("packet.zig");
const ra8_session = @import("ra8_session");
const stop_machine = @import("ra8_session").stop_machine;
const test_ram = @import("test_ram.zig");

pub const Error = error{NoSpace};

/// ITM text sent to gdb as `O` packets.
pub const console = @import("console.zig");
const core_view = @import("ra8_session").core_view;

/// The Z and z requests, reached through here so tests see them.
const points = @import("points.zig");
pub const poll = @import("poll.zig");

/// One connection served end to end.
pub const server = @import("server.zig");
const session_api = @import("ra8_session").api;

/// Debugger stores handed on to the debug unit models.
pub const units = @import("units.zig");

/// Run control on the Zig core (RA8EMU-118).
pub const zig_run = @import("zig.zig");

/// The `g` order, which is target.xml's order: r0 to r12, sp, lr, pc, xpsr.
pub const registers = [_]Cortex{
    .r0, .r1,  .r2,  .r3,  .r4, .r5, .r6, .r7,   .r8,
    .r9, .r10, .r11, .r12, .sp, .lr, .pc, .xpsr,
};

/// The largest packet the stub reads, in bytes, as qSupported tells gdb.
pub const packet_size: usize = 0x1000;

/// gdb's SIGTRAP: the machine stopped where the debugger asked it to.
pub const halted = "S05";

const supported = std.fmt.comptimePrint("PacketSize={x};qXfer:features:read+", .{packet_size});
const reverse_supported = supported ++ ";ReverseContinue+;ReverseStep+";
const xfer = "qXfer:features:read:";
const memory_error = "E01";
const request_error = "E00";

pub const Dispatch = struct {
    machine: ?*stop_machine.Machine = null,
    /// With a Zig session attached, run control and threads go to it, and
    /// everything else is answered for the core it has selected.
    zig: ?*zig_run.Target = null,
    /// Where registers and memory are read. Without one, the requests that
    /// need a core get the empty reply.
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
        if (self.zig) |live| return answerZig(live, request, out);
        if (std.mem.startsWith(u8, request, xfer)) return self.readFeatures(request[xfer.len..], out);
        if (std.mem.eql(u8, request, "qAttached")) return copy(out, "1");
        if (std.mem.startsWith(u8, request, "vFlash")) return self.answerFlash(request, out);
        if (needsCore(request[0]) and self.view == null) return out[0..0];
        return self.answerPacket(request, out);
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
            'g' => self.allRegisters(out),
            'p' => self.oneRegister(request[1..], out),
            'm' => self.memory(request[1..], out),
            'G' => self.setAll(request[1..], out),
            'P' => self.setOne(request[1..], out),
            'M' => self.store(request[1..], .hex, out),
            'X' => self.store(request[1..], .binary, out),
            'Z', 'z' => if (self.machine) |machine| points.answer(machine, request, out) else out[0..0],
            'H' => copy(out, "OK"),
            else => out[0..0],
        };
    }

    fn readFeatures(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        const info = if (self.session) |s| s.coreInfo(self.core) else null;
        return features.readFor(info, args, out);
    }

    fn supportsReverse(self: Dispatch) bool {
        const live = self.zig orelse return false;
        if (live.transport) |plane| return plane.history != null;
        return live.session.history != null;
    }

    /// The core registers and memory are read from and written to.
    fn target(self: Dispatch) core_view.View {
        return self.view.?;
    }

    fn needsCore(kind: u8) bool {
        return switch (kind) {
            'g', 'p', 'm', 'G', 'P', 'M', 'X' => true,
            else => false,
        };
    }

    fn allRegisters(self: Dispatch, out: []u8) Error![]const u8 {
        var at: usize = 0;
        for (registers) |which| {
            const value = self.target().register(which) catch return copy(out, request_error);
            try word(out, &at, value);
        }
        return out[0..at];
    }

    fn oneRegister(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        const index = std.fmt.parseInt(usize, args, 16) catch return copy(out, request_error);
        if (index >= registers.len) return copy(out, request_error);
        const value = self.target().register(registers[index]) catch return copy(out, request_error);
        var at: usize = 0;
        try word(out, &at, value);
        return out[0..at];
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
                try hexByte(out, &at, byte);
            }
            done += take;
        }
        return out[0..at];
    }

    fn setAll(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        if (args.len != registers.len * 8) return copy(out, request_error);
        for (registers, 0..) |which, index| {
            const value = parseWord(args[index * 8 ..][0..8]) orelse return copy(out, request_error);
            if (self.session) |s| {
                s.setRegister(self.core, which, value) catch return copy(out, request_error);
            } else {
                self.target().setRegister(which, value) catch return copy(out, request_error);
            }
        }
        return copy(out, "OK");
    }

    fn setOne(self: Dispatch, args: []const u8, out: []u8) Error![]const u8 {
        const equals = std.mem.indexOfScalar(u8, args, '=') orelse return copy(out, request_error);
        const index = std.fmt.parseInt(usize, args[0..equals], 16) catch return copy(out, request_error);
        const text = args[equals + 1 ..];
        if (index >= registers.len or text.len != 8) return copy(out, request_error);
        const value = parseWord(text[0..8]) orelse return copy(out, request_error);
        if (self.session) |s| {
            s.setRegister(self.core, registers[index], value) catch return copy(out, request_error);
        } else {
            self.target().setRegister(registers[index], value) catch return copy(out, request_error);
        }
        return copy(out, "OK");
    }

    /// `M addr,length:hex` and `X addr,length:bytes`. An `X` of length zero
    /// is gdb probing whether binary writes work, and is answered OK.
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

    /// `vFlashErase:addr,len`, `vFlashWrite:addr:data`, `vFlashDone` (`load` support, RA8EMU-1711).
    fn answerFlash(self: Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        if (self.view == null) return copy(out, request_error);
        if (std.mem.eql(u8, request, "vFlashDone")) return copy(out, "OK");
        if (std.mem.startsWith(u8, request, "vFlashErase:")) {
            return self.flashErase(request["vFlashErase:".len..], out);
        }
        if (std.mem.startsWith(u8, request, "vFlashWrite:")) {
            return self.flashWrite(request["vFlashWrite:".len..], out);
        }
        return out[0..0];
    }

    fn flashErase(self: Dispatch, spec: []const u8, out: []u8) Error![]const u8 {
        const comma = std.mem.indexOfScalar(u8, spec, ',') orelse return copy(out, request_error);
        const addr = std.fmt.parseInt(u32, spec[0..comma], 16) catch return copy(out, request_error);
        const len = std.fmt.parseInt(usize, spec[comma + 1 ..], 16) catch return copy(out, request_error);
        const erased: [64]u8 = @splat(0xFF);
        var done: usize = 0;
        while (done < len) {
            const take = @min(erased.len, len - done);
            self.writeChunk(addr +% @as(u32, @intCast(done)), erased[0..take]) catch return copy(out, memory_error);
            done += take;
        }
        return copy(out, "OK");
    }

    fn flashWrite(self: Dispatch, spec: []const u8, out: []u8) Error![]const u8 {
        const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return copy(out, request_error);
        const addr = std.fmt.parseInt(u32, spec[0..colon], 16) catch return copy(out, request_error);
        const data = spec[colon + 1 ..];
        var done: usize = 0;
        while (done < data.len) {
            const take = @min(@as(usize, 64), data.len - done);
            const where = addr +% @as(u32, @intCast(done));
            self.writeChunk(where, data[done..][0..take]) catch return copy(out, memory_error);
            done += take;
        }
        if (self.machine) |machine| units.forward(self.target(), machine, addr, data.len);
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

/// Eight hex digits in target (little-endian) byte order, as `G` and `P`
/// carry a register.
fn parseWord(text: *const [8]u8) ?u32 {
    var bytes: [4]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return null;
    return std.mem.readInt(u32, &bytes, .little);
}

/// A register as gdb wants it: the four bytes in target (little-endian)
/// order, two hex digits each.
fn word(out: []u8, at: *usize, value: u32) Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    for (bytes) |byte| {
        try hexByte(out, at, byte);
    }
}

fn hexByte(out: []u8, at: *usize, byte: u8) Error!void {
    if (at.* + 2 > out.len) return error.NoSpace;
    const digits = std.fmt.hex(byte);
    out[at.*] = digits[0];
    out[at.* + 1] = digits[1];
    at.* += 2;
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

test "the halt reason, qSupported and qAttached" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try stub.answer("?", &out));
    try std.testing.expectEqualStrings(
        "PacketSize=1000;qXfer:features:read+",
        try stub.answer("qSupported:multiprocess+;swbreak+", &out),
    );
    try std.testing.expectEqualStrings("1", try stub.answer("qAttached", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg0", &out));
}

test "an unknown request gets the empty reply" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", try stub.answer("vMustReplyEmpty", &out));
    try std.testing.expectEqualStrings("", try stub.answer("", &out));
}

// Words go out little-endian: r0 = 0x11223344 reads as 44332211.
test "g is seventeen little-endian words in target.xml order" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [256]u8 = undefined;
    const all = try stub.answer("g", &out);
    try std.testing.expectEqual(@as(usize, 17 * 8), all.len);
    try std.testing.expectEqualStrings("44332211", all[0..8]);
    try std.testing.expectEqualStrings("0c000000", all[12 * 8 .. 13 * 8]);
    try std.testing.expectEqualStrings("001f0022", all[13 * 8 .. 14 * 8]);
    try std.testing.expectEqualStrings("18000022", all[15 * 8 .. 16 * 8]);
}

test "p reads one register by its target.xml number" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("18000022", try stub.answer("pf", &out));
    try std.testing.expectEqualStrings("44332211", try stub.answer("p0", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("p11", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("pzz", &out));
}

test "m reads memory as hex, and an unmapped span is E01" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("deadbeef0102", try stub.answer("m22000000,6", &out));
    try std.testing.expectEqualStrings("E01", try stub.answer("m90000000,4", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("m22000000", &out));
}

test "an m reply that would not fit says so" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [8]u8 = undefined;
    try std.testing.expectError(error.NoSpace, stub.answer("m22000000,40", &out));
}

test "P writes one register, sent little-endian, and p reads it back" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer("P3=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try rig.view().register(.r3));
    try std.testing.expectEqualStrings("78563412", try stub.answer("p3", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P11=00000000", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P3=1234", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("P3", &out));
}

test "G writes all seventeen registers from what g sent" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var read: [256]u8 = undefined;
    var sent: [256]u8 = undefined;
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

test "M writes hex and X writes binary, and m reads both back" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer("M22000000,2:cafe", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("X22000002,4:\x23\x24\x7d\x2a", &out));
    try std.testing.expectEqualStrings("cafe23247d2a", try stub.answer("m22000000,6", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("X22000000,0:", &out));
}

test "a write that does not match its length, or lands nowhere, is refused" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("E00", try stub.answer("M22000000,4:cafe", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("M22000000,2:caf", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("X22000000,2", &out));
    try std.testing.expectEqualStrings("E01", try stub.answer("M90000000,2:cafe", &out));
}

// Without a stop machine Z is not supported; with one it reaches the tables.
test "Z goes to the stop machine when one is attached" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    var out: [16]u8 = undefined;
    const bare = Dispatch{ .view = rig.view() };
    try std.testing.expectEqualStrings("", try bare.answer("Z0,22000008,2", &out));
    var machine = ra8_session.stop_machine.Machine{};
    const stub = Dispatch{ .view = rig.view(), .machine = &machine };
    try std.testing.expectEqualStrings("OK", try stub.answer("Z0,22000008,2", &out));
    try std.testing.expect(machine.breaks.find(0x2200_0008) != null);
}

test "dispatch rejects overflowing memory read length without panicking" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [64]u8 = undefined;
    const huge = if (@sizeOf(usize) == 8) "m22000000,8000000000000000" else "m22000000,80000000";
    try std.testing.expectError(error.NoSpace, stub.answer(huge, &out));
}

test "vFlashErase, vFlashWrite, and vFlashDone write target memory (RA8EMU-1711)" {
    var rig: test_ram.Rig = .{};
    try open(&rig);
    const stub = Dispatch{ .view = rig.view() };
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer("vFlashErase:22000000,4", &out));
    var buf: [4]u8 = undefined;
    try rig.view().read(test_base, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF }, &buf);
    try std.testing.expectEqualStrings("OK", try stub.answer("vFlashWrite:22000000:\x11\x22\x33\x44", &out));
    try rig.view().read(test_base, &buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x11, 0x22, 0x33, 0x44 }, &buf);
    try std.testing.expectEqualStrings("OK", try stub.answer("vFlashDone", &out));
}
