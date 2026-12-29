//! RV32IMC target support for `multi_arch.zig`: XML, registers, memory,
//! breakpoints, Z2..Z4 watchpoints, and chunked/pumped execution with Ctrl-C.
const std = @import("std");

const debug_session = @import("ra8_session").session;
const packet = @import("packet.zig");
const riscv = @import("ra8_chip").core.riscv;
const rv32_watch = @import("rv32_watch.zig");

pub const Error = packet.Error;
const copy = packet.copy;

pub const reg_count: usize = 33;
pub const max_points: usize = rv32_watch.max_points;
pub const Watch = rv32_watch.Watch;
pub const WatchHit = rv32_watch.WatchHit;
const WatchBus = rv32_watch.WatchBus;

const request_error = "E00";
const memory_error = "E01";
const table_full = "E0E";

const reg_names = [reg_count][]const u8{
    "zero", "ra", "sp",  "gp",  "tp", "t0", "t1", "t2",
    "fp",   "s1", "a0",  "a1",  "a2", "a3", "a4", "a5",
    "a6",   "a7", "s2",  "s3",  "s4", "s5", "s6", "s7",
    "s8",   "s9", "s10", "s11", "t3", "t4", "t5", "t6",
    "pc",
};

pub const target_xml: []const u8 = buildXml();

fn buildXml() []const u8 {
    comptime {
        var xml: []const u8 = "<?xml version=\"1.0\"?>\n" ++
            "<target version=\"1.0\">\n" ++
            "<architecture>riscv:rv32</architecture>\n" ++
            "<feature name=\"org.gnu.gdb.riscv.cpu\">\n";
        for (reg_names) |reg| {
            xml = xml ++ "<reg name=\"" ++ reg ++ "\" bitsize=\"32\"/>\n";
        }
        return xml ++ "</feature>\n</target>\n";
    }
}

pub const State = struct {
    cpu: ?*riscv.cpu.Cpu = null,
    bus: ?riscv.bus.Bus = null,
    breaks: [max_points]?u32 = @splat(null),
    watches: [max_points]?Watch = @splat(null),
    run_budget: u32 = 4096,
    poll: ?debug_session.Poll = null,
    pump: bool = false,
    pending: bool = false,
    last_watch: ?WatchHit = null,
    last_interrupt: bool = false,

    pub fn attached(self: State) bool {
        return self.cpu != null and self.bus != null;
    }

    pub fn readAllRegs(self: State, out: []u8) Error![]const u8 {
        const cpu = self.cpu orelse return copy(out, request_error);
        if (reg_count * 8 > out.len) return error.NoSpace;
        var at: usize = 0;
        for (0..32) |i| {
            writeLeWordHex(out, &at, cpu.readReg(@intCast(i)));
        }
        writeLeWordHex(out, &at, cpu.pc);
        return out[0..at];
    }

    pub fn writeAllRegs(self: *State, payload: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.cpu orelse return copy(out, request_error);
        if (payload.len != reg_count * 8) return copy(out, request_error);
        for (0..32) |i| {
            const val = parseLeWordHex(payload[i * 8 ..][0..8]) orelse return copy(out, request_error);
            cpu.writeReg(@intCast(i), val);
        }
        cpu.pc = parseLeWordHex(payload[32 * 8 ..][0..8]) orelse return copy(out, request_error);
        return copy(out, "OK");
    }

    pub fn readOneReg(self: State, arg: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.cpu orelse return copy(out, request_error);
        const reg = std.fmt.parseInt(u32, arg, 16) catch return copy(out, request_error);
        if (reg > 32) return copy(out, request_error);
        if (out.len < 8) return error.NoSpace;
        var at: usize = 0;
        writeLeWordHex(out, &at, if (reg == 32) cpu.pc else cpu.readReg(@intCast(reg)));
        return out[0..8];
    }

    pub fn writeOneReg(self: *State, arg: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.cpu orelse return copy(out, request_error);
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return copy(out, request_error);
        const reg = std.fmt.parseInt(u32, arg[0..eq], 16) catch return copy(out, request_error);
        const val_hex = arg[eq + 1 ..];
        if (val_hex.len != 8) return copy(out, request_error);
        const val = parseLeWordHex(val_hex[0..8]) orelse return copy(out, request_error);
        if (reg < 32) {
            cpu.writeReg(@intCast(reg), val);
        } else if (reg == 32) {
            cpu.pc = val;
        } else {
            return copy(out, request_error);
        }
        return copy(out, "OK");
    }

    pub fn readMem(self: State, arg: []const u8, out: []u8) Error![]const u8 {
        const mem = self.bus orelse return copy(out, memory_error);
        const comma = std.mem.indexOfScalar(u8, arg, ',') orelse return copy(out, request_error);
        const addr = std.fmt.parseInt(u32, arg[0..comma], 16) catch return copy(out, request_error);
        const len = std.fmt.parseInt(usize, arg[comma + 1 ..], 16) catch return copy(out, request_error);
        if (len > out.len / 2) return error.NoSpace;
        const digits = "0123456789abcdef";
        for (0..len) |i| {
            const byte = mem.read8(addr +% @as(u32, @intCast(i))) catch return copy(out, memory_error);
            out[i * 2] = digits[byte >> 4];
            out[i * 2 + 1] = digits[byte & 0xF];
        }
        return out[0 .. len * 2];
    }

    pub fn writeMem(self: State, arg: []const u8, binary: bool, out: []u8) Error![]const u8 {
        const mem = self.bus orelse return copy(out, memory_error);
        const spec = parseMemWrite(arg) orelse return copy(out, request_error);
        const reply = if (binary) writeMemBinary(mem, spec) else writeMemHex(mem, spec);
        return copy(out, reply);
    }

    pub fn point(self: *State, req: []const u8, out: []u8) Error![]const u8 {
        const parsed = parsePoint(req) orelse return copy(out, request_error);
        if (parsed.kind < '0' or parsed.kind > '4') return out[0..0];
        if (parsed.kind == '0' or parsed.kind == '1') {
            return self.applyBreak(parsed.set, parsed.addr, out);
        }
        return self.applyWatch(parsed.set, parsed.kind, parsed.addr, parsed.len, out);
    }

    fn applyBreak(self: *State, set: bool, addr: u32, out: []u8) Error![]const u8 {
        if (!set) {
            self.clearBreakpoint(addr);
            return copy(out, "OK");
        }
        return copy(out, if (self.addBreakpoint(addr)) "OK" else table_full);
    }

    fn applyWatch(self: *State, set: bool, kind: u8, addr: u32, len: u32, out: []u8) Error![]const u8 {
        if (len == 0) return copy(out, request_error);
        const w: Watch = .{ .addr = addr, .len = len, .kind = rv32_watch.kindOf(kind) };
        if (!set) return copy(out, if (self.clearWatch(w)) "OK" else request_error);
        return copy(out, if (self.addWatch(w)) "OK" else table_full);
    }

    pub fn stopReply(self: State, tid: u32, out: []u8) Error![]const u8 {
        if (self.pending) return out[0..0];
        if (self.last_interrupt) return printBuf(out, "T02thread:{x};", .{tid});
        if (self.last_watch) |hit| {
            return printBuf(out, "T05{s}:{x:0>8};thread:{x};", .{ hit.tag(), hit.addr, tid });
        }
        return printBuf(out, "T05thread:{x};", .{tid});
    }

    pub fn step(self: *State, tid: u32, out: []u8) Error![]const u8 {
        const cpu = self.cpu orelse return copy(out, request_error);
        const mem = self.bus orelse return copy(out, request_error);
        var wb: WatchBus = .{ .inner = mem, .watches = &self.watches };
        self.last_watch = null;
        self.last_interrupt = false;
        _ = cpu.step(wb.bus());
        self.last_watch = wb.hit;
        return self.stopReply(tid, out);
    }

    pub fn cont(self: *State, tid: u32, poll_override: ?debug_session.Poll, out: []u8) Error![]const u8 {
        if (self.pump) return self.contPump(tid, out);
        const active_poll = poll_override orelse self.poll;
        self.last_watch = null;
        self.last_interrupt = false;
        while (true) {
            const done = self.runChunk() catch return copy(out, request_error);
            if (done) return self.stopReply(tid, out);
            const p = active_poll orelse return self.stopReply(tid, out);
            if (p.check(p.context)) {
                self.last_interrupt = true;
                return self.stopReply(tid, out);
            }
        }
    }

    fn contPump(self: *State, tid: u32, out: []u8) Error![]const u8 {
        if (self.pending) return out[0..0];
        self.last_watch = null;
        self.last_interrupt = false;
        const done = self.runChunk() catch return copy(out, request_error);
        if (!done) {
            self.pending = true;
            return out[0..0];
        }
        return self.stopReply(tid, out);
    }

    pub fn pumpTick(self: *State, tid: u32, out: []u8) Error![]const u8 {
        if (!self.pending) return out[0..0];
        const done = self.runChunk() catch {
            self.pending = false;
            return copy(out, request_error);
        };
        if (done) {
            self.pending = false;
            return self.stopReply(tid, out);
        }
        if (self.poll) |p| {
            if (p.check(p.context)) {
                self.pending = false;
                self.last_interrupt = true;
                return self.stopReply(tid, out);
            }
        }
        return out[0..0];
    }

    fn runChunk(self: *State) error{NoCore}!bool {
        const cpu = self.cpu orelse return error.NoCore;
        const mem = self.bus orelse return error.NoCore;
        var wb: WatchBus = .{ .inner = mem, .watches = &self.watches };
        const view = wb.bus();
        var steps: u32 = 0;
        while (steps < self.run_budget) : (steps += 1) {
            const outcome = cpu.step(view);
            if (wb.hit) |hit| {
                self.last_watch = hit;
                return true;
            }
            if (outcome == .ebreak or outcome == .halted) return true;
            if (self.hasBreakpoint(cpu.pc)) return true;
        }
        return false;
    }

    fn addBreakpoint(self: *State, addr: u32) bool {
        if (self.hasBreakpoint(addr)) return true;
        for (&self.breaks) |*slot| {
            if (slot.* == null) {
                slot.* = addr;
                return true;
            }
        }
        return false;
    }

    fn clearBreakpoint(self: *State, addr: u32) void {
        for (&self.breaks) |*slot| {
            if (slot.* == addr) slot.* = null;
        }
    }

    fn hasBreakpoint(self: State, pc: u32) bool {
        for (self.breaks) |bp| {
            if (bp == pc) return true;
        }
        return false;
    }

    fn addWatch(self: *State, w: Watch) bool {
        for (self.watches) |existing| {
            if (existing) |e| {
                if (e.addr == w.addr and e.len == w.len and e.kind == w.kind) return true;
            }
        }
        for (&self.watches) |*slot| {
            if (slot.* == null) {
                slot.* = w;
                return true;
            }
        }
        return false;
    }

    fn clearWatch(self: *State, w: Watch) bool {
        for (&self.watches) |*slot| {
            if (slot.*) |e| {
                if (e.addr == w.addr and e.len == w.len and e.kind == w.kind) {
                    slot.* = null;
                    return true;
                }
            }
        }
        return false;
    }
};

const PointSpec = struct { set: bool, kind: u8, addr: u32, len: u32 };

fn parsePoint(req: []const u8) ?PointSpec {
    if (req.len < 4 or req[2] != ',') return null;
    const rest = req[3..];
    if (std.mem.indexOfScalar(u8, rest, ';') != null) return null;
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const addr = std.fmt.parseInt(u32, rest[0..comma], 16) catch return null;
    const len = std.fmt.parseInt(u32, rest[comma + 1 ..], 16) catch return null;
    return .{ .set = req[0] == 'Z', .kind = req[1], .addr = addr, .len = len };
}

const MemWriteSpec = struct { addr: u32, len: usize, data: []const u8 };

fn parseMemWrite(arg: []const u8) ?MemWriteSpec {
    const colon = std.mem.indexOfScalar(u8, arg, ':') orelse return null;
    const comma = std.mem.indexOfScalar(u8, arg[0..colon], ',') orelse return null;
    const addr = std.fmt.parseInt(u32, arg[0..comma], 16) catch return null;
    const len = std.fmt.parseInt(usize, arg[comma + 1 .. colon], 16) catch return null;
    return .{ .addr = addr, .len = len, .data = arg[colon + 1 ..] };
}

fn writeMemBinary(mem: riscv.bus.Bus, spec: MemWriteSpec) []const u8 {
    if (spec.data.len != spec.len) return request_error;
    for (spec.data, 0..) |b, i| {
        mem.write8(spec.addr +% @as(u32, @intCast(i)), b) catch return memory_error;
    }
    return "OK";
}

fn writeMemHex(mem: riscv.bus.Bus, spec: MemWriteSpec) []const u8 {
    if (spec.data.len % 2 != 0 or spec.data.len / 2 != spec.len) return request_error;
    for (0..spec.len) |i| {
        const byte = std.fmt.parseInt(u8, spec.data[i * 2 ..][0..2], 16) catch return request_error;
        mem.write8(spec.addr +% @as(u32, @intCast(i)), byte) catch return memory_error;
    }
    return "OK";
}

fn writeLeWordHex(out: []u8, at: *usize, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    @memcpy(out[at.* .. at.* + 8], &hex);
    at.* += 8;
}

fn parseLeWordHex(hex: *const [8]u8) ?u32 {
    var bytes: [4]u8 = undefined;
    for (0..4) |i| {
        bytes[i] = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null;
    }
    return std.mem.readInt(u32, &bytes, .little);
}

fn printBuf(out: []u8, comptime fmt: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.bufPrint(out, fmt, args) catch return error.NoSpace;
}

test "RV32 Z2 write watchpoint stops with watch: tag and Ctrl-C interrupts continuous loop" {
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    try rv_ram.loadWords(0x4080_0000, &.{ 0x4080_02B7, 0x0420_0313, 0x0862_A023, 0x0000_006F });
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);
    var state: State = .{ .cpu = &rv_cpu, .bus = rv_ram.bus(), .run_budget = 8 };
    var out: [128]u8 = undefined;

    try std.testing.expectEqualStrings("OK", try state.point("Z2,40800080,4", &out));
    try std.testing.expectEqualStrings("E00", try state.point("Z0,40800000,4;X1,0", &out));
    try std.testing.expectEqualStrings("T05watch:40800080;thread:3;", try state.cont(3, null, &out));
    try std.testing.expectEqualStrings("OK", try state.point("z2,40800080,4", &out));

    const Poll = struct {
        checks: u32 = 0,
        fn check(ctx: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.checks += 1;
            return self.checks >= 3;
        }
    };
    var poll: Poll = .{};
    const reply = try state.cont(3, .{ .context = &poll, .check = Poll.check }, &out);
    try std.testing.expectEqualStrings("T02thread:3;", reply);
    try std.testing.expectEqual(@as(u32, 3), poll.checks);
}
