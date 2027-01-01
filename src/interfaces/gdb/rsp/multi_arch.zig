//! GDB Remote Serial Protocol multi-architecture helper (RA8EMU-1469).
//!
//! Coordinates thread/core selection between Armv8.1-M / Armv8-M (`Dispatch`)
//! and the co-simulated ESP32-C6 RISC-V RV32IMC core (`ra8_chip.core.riscv`):
//! - Thread 1: CPU0 Cortex-M85 (`armv8.1-m.main`)
//! - Thread 2: CPU1 Cortex-M33 (`armv8-m.main`, when `arm_has_cpu1` is true)
//! - Thread 3: CO0 ESP32-C6 (`riscv:rv32`)
const std = @import("std");

const debug_session = @import("ra8_session").session;
const packet = @import("packet.zig");
const riscv = @import("ra8_chip").core.riscv;
const rsp_dispatch = @import("dispatch.zig");
const rv32 = @import("multi_arch_rv32.zig");
const test_ram = @import("test_ram.zig");

pub const Error = packet.Error;
const copy = packet.copy;

pub const Arch = enum { armv8_1m, armv8m, rv32imc };

pub const ThreadId = struct {
    pub const arm_cpu0: u32 = 1;
    pub const arm_cpu1: u32 = 2;
    pub const rv32_c6: u32 = 3;
};

pub const Rv32Target = struct {
    cpu: *riscv.cpu.Cpu,
    bus: riscv.bus.Bus,
};

pub const rv32_reg_count: usize = rv32.reg_count;
pub const max_breakpoints: usize = rv32.max_points;
pub const rv32_target_xml: []const u8 = rv32.target_xml;

const xfer_prefix = "qXfer:features:read:";
const request_error = "E00";
const supported_base =
    "PacketSize=1000;qXfer:features:read+;qXfer:memory-map:read+;QStartNoAckMode+;vContSupported+";
const supported_reverse = supported_base ++ ";ReverseContinue+;ReverseStep+";

const VcontPick = struct {
    action: u8,
    tid: u32,
};

const VcontAcc = struct {
    step: ?VcontPick = null,
    cont: ?VcontPick = null,
    fallback: ?VcontPick = null,
    seen: bool = false,
};

/// Multi-arch RSP coordinator attached to an Arm `Dispatch` and optional RV32IMC core.
pub const MultiArch = struct {
    arm_has_cpu1: bool = false,
    rv32_cpu: ?*riscv.cpu.Cpu = null,
    rv32_bus: ?riscv.bus.Bus = null,
    selected_g: u32 = ThreadId.arm_cpu0,
    selected_c: u32 = ThreadId.arm_cpu0,
    rv32_state: rv32.State = .{},
    rv32_run_budget: u32 = 4096,
    poll: ?debug_session.Poll = null,
    pump: bool = false,

    fn syncRv32(self: *MultiArch) void {
        self.rv32_state.cpu = self.rv32_cpu;
        self.rv32_state.bus = self.rv32_bus;
        self.rv32_state.run_budget = self.rv32_run_budget;
        if (self.poll) |p| self.rv32_state.poll = p;
        self.rv32_state.pump = self.pump;
    }

    pub fn hasRv32(self: MultiArch) bool {
        return self.rv32_cpu != null and self.rv32_bus != null;
    }

    pub fn archOf(self: MultiArch, tid: u32) Arch {
        if (tid == ThreadId.rv32_c6 and self.hasRv32()) return .rv32imc;
        if (tid == ThreadId.arm_cpu1 and self.arm_has_cpu1) return .armv8m;
        return .armv8_1m;
    }

    pub fn selectedArch(self: MultiArch) Arch {
        return self.archOf(self.selected_g);
    }

    pub fn isAlive(self: MultiArch, tid: u32) bool {
        return switch (tid) {
            ThreadId.arm_cpu0 => true,
            ThreadId.arm_cpu1 => self.arm_has_cpu1,
            ThreadId.rv32_c6 => self.hasRv32(),
            else => false,
        };
    }

    pub fn selectThread(self: *MultiArch, tid: u32) bool {
        if (!self.isAlive(tid)) return false;
        self.selected_g = tid;
        self.selected_c = tid;
        return true;
    }

    pub fn rv32Pending(self: MultiArch) bool {
        return self.rv32_state.pending;
    }

    pub fn pumpTick(self: *MultiArch, out: []u8) Error![]const u8 {
        self.syncRv32();
        return self.rv32_state.pumpTick(ThreadId.rv32_c6, out);
    }

    /// Answer one GDB RSP packet, routing to Arm or RV32IMC according to `Hg`/`Hc`.
    pub fn answer(self: *MultiArch, arm: rsp_dispatch.Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        if (request.len == 0) return out[0..0];
        self.syncRv32();
        if (std.mem.startsWith(u8, request, "qSupported")) {
            return copy(out, if (arm.supportsReverse()) supported_reverse else supported_base);
        }
        if (std.mem.eql(u8, request, "QStartNoAckMode")) return copy(out, "OK");
        if (std.mem.eql(u8, request, "qfThreadInfo")) return self.threadList(out);
        if (std.mem.eql(u8, request, "qsThreadInfo")) return copy(out, "l");
        if (std.mem.startsWith(u8, request, "qThreadExtraInfo,")) {
            return self.threadExtraInfo(request["qThreadExtraInfo,".len..], out);
        }
        if (std.mem.eql(u8, request, "qC")) return printBuf(out, "QC{x}", .{self.selected_g});
        if (request[0] == 'H') return self.handleSelect(arm, request, out);
        if (request[0] == 'T') return self.handleAlive(request[1..], out);
        if (std.mem.eql(u8, request, "vCont?")) return copy(out, "vCont;c;C;s;S");
        if (std.mem.startsWith(u8, request, "vCont;")) return self.handleVcont(arm, request[6..], out);
        return self.routeTarget(arm, request, out);
    }

    fn routeTarget(self: *MultiArch, arm: rsp_dispatch.Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        const is_run = request[0] == 's' or request[0] == 'c';
        const tid = if (is_run) self.selected_c else self.selected_g;
        if (self.archOf(tid) == .rv32imc) return self.answerRv32(arm, request, out);
        self.syncArmCore(arm, tid);
        return arm.answer(request, out);
    }

    fn syncArmCore(self: MultiArch, arm: rsp_dispatch.Dispatch, tid: u32) void {
        _ = self;
        const live = arm.zig orelse return;
        const core = if (tid == ThreadId.arm_cpu1) @as(@TypeOf(live.session.currentCore()), .cpu1) else .cpu0;
        live.session.switchTo(core) catch |err| {
            std.log.warn("multi_arch: switchTo failed: {s}", .{@errorName(err)});
        };
    }

    fn threadList(self: MultiArch, out: []u8) Error![]const u8 {
        if (self.arm_has_cpu1 and self.hasRv32()) return copy(out, "m1,2,3");
        if (self.arm_has_cpu1) return copy(out, "m1,2");
        if (self.hasRv32()) return copy(out, "m1,3");
        return copy(out, "m1");
    }

    fn threadExtraInfo(self: MultiArch, tid_text: []const u8, out: []u8) Error![]const u8 {
        const tid = std.fmt.parseInt(u32, tid_text, 16) catch return copy(out, request_error);
        if (!self.isAlive(tid)) return copy(out, request_error);
        const label: []const u8 = switch (tid) {
            ThreadId.arm_cpu0 => "CPU0 Cortex-M85 (armv8.1-m)",
            ThreadId.arm_cpu1 => "CPU1 Cortex-M33 (armv8-m)",
            ThreadId.rv32_c6 => "CO0 ESP32-C6 (riscv:rv32imc)",
            else => return copy(out, request_error),
        };
        if (label.len * 2 > out.len) return error.NoSpace;
        const digits = "0123456789abcdef";
        for (label, 0..) |ch, i| {
            out[i * 2] = digits[ch >> 4];
            out[i * 2 + 1] = digits[ch & 0xF];
        }
        return out[0 .. label.len * 2];
    }

    fn handleSelect(self: *MultiArch, arm: rsp_dispatch.Dispatch, req: []const u8, out: []u8) Error![]const u8 {
        if (req.len < 3 or (req[1] != 'g' and req[1] != 'c')) return copy(out, request_error);
        const arg = req[2..];
        if (std.mem.eql(u8, arg, "0") or std.mem.eql(u8, arg, "-1")) return copy(out, "OK");
        const tid = std.fmt.parseInt(u32, arg, 16) catch return copy(out, request_error);
        if (!self.isAlive(tid)) return copy(out, request_error);
        if (req[1] == 'g') {
            self.selected_g = tid;
        } else {
            self.selected_c = tid;
        }
        if (self.archOf(tid) != .rv32imc and arm.zig != null) return arm.answer(req, out);
        return copy(out, "OK");
    }

    fn handleAlive(self: MultiArch, arg: []const u8, out: []u8) Error![]const u8 {
        const tid = std.fmt.parseInt(u32, arg, 16) catch return copy(out, request_error);
        return copy(out, if (self.isAlive(tid)) "OK" else request_error);
    }

    fn handleVcont(self: *MultiArch, arm: rsp_dispatch.Dispatch, actions: []const u8, out: []u8) Error![]const u8 {
        const pick = self.parseVcont(actions) orelse return copy(out, request_error);
        self.selected_c = pick.tid;
        if (self.archOf(pick.tid) != .rv32imc) {
            var req_buf: [24]u8 = undefined;
            const forwarded = std.fmt.bufPrint(&req_buf, "vCont;{c}:{x}", .{ pick.action, pick.tid }) catch
                return copy(out, request_error);
            return arm.answer(forwarded, out);
        }
        return switch (pick.action) {
            's', 'S' => self.rv32_state.step(ThreadId.rv32_c6, out),
            'c', 'C' => self.rv32_state.cont(ThreadId.rv32_c6, armPoll(arm), out),
            else => copy(out, request_error),
        };
    }

    fn parseVcont(self: MultiArch, actions: []const u8) ?VcontPick {
        var iter = std.mem.splitScalar(u8, actions, ';');
        var acc: VcontAcc = .{};
        while (iter.next()) |token| {
            if (!self.applyVcontToken(token, &acc)) return null;
        }
        if (!acc.seen) return null;
        return acc.step orelse acc.cont orelse acc.fallback;
    }

    fn applyVcontToken(self: MultiArch, token: []const u8, acc: *VcontAcc) bool {
        if (token.len == 0) return false;
        acc.seen = true;
        const act = token[0];
        if (act != 'c' and act != 'C' and act != 's' and act != 'S' and act != 't') return false;
        const parsed_tid = self.parseVcontTid(token) orelse return false;
        if (act == 't') return true;
        if (parsed_tid) |tid| {
            const is_step = act == 's' or act == 'S';
            if (is_step and acc.step == null) acc.step = .{ .action = act, .tid = tid };
            if (!is_step and acc.cont == null) acc.cont = .{ .action = act, .tid = tid };
            return true;
        }
        if (acc.fallback == null) acc.fallback = .{ .action = act, .tid = self.selected_c };
        return true;
    }

    /// Returns `null` on parse/alive error, or `?u32` (null inside means catch-all `0`/`-1`/omitted).
    fn parseVcontTid(self: MultiArch, token: []const u8) ??u32 {
        const colon = std.mem.indexOfScalar(u8, token, ':') orelse return @as(?u32, null);
        const tid_text = token[colon + 1 ..];
        if (std.mem.eql(u8, tid_text, "0") or std.mem.eql(u8, tid_text, "-1")) return @as(?u32, null);
        const tid = std.fmt.parseInt(u32, tid_text, 16) catch return null;
        if (!self.isAlive(tid)) return null;
        return tid;
    }

    fn answerRv32(self: *MultiArch, arm: rsp_dispatch.Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        if (std.mem.startsWith(u8, request, xfer_prefix)) {
            return readXmlSlice(rv32.target_xml, request[xfer_prefix.len..], out);
        }
        if (std.mem.eql(u8, request, "qAttached")) return copy(out, "1");
        if (std.mem.startsWith(u8, request, "qRcmd")) return arm.answer(request, out);
        return switch (request[0]) {
            '?' => self.rv32_state.stopReply(ThreadId.rv32_c6, out),
            'g' => self.rv32_state.readAllRegs(out),
            'G' => self.rv32_state.writeAllRegs(request[1..], out),
            'p' => self.rv32_state.readOneReg(request[1..], out),
            'P' => self.rv32_state.writeOneReg(request[1..], out),
            'm' => self.rv32_state.readMem(request[1..], out),
            'M' => self.rv32_state.writeMem(request[1..], false, out),
            'X' => self.rv32_state.writeMem(request[1..], true, out),
            'Z', 'z' => self.rv32_state.point(request, out),
            's' => self.rv32_state.step(ThreadId.rv32_c6, out),
            'c' => self.rv32_state.cont(ThreadId.rv32_c6, armPoll(arm), out),
            else => out[0..0],
        };
    }
};

fn armPoll(arm: rsp_dispatch.Dispatch) ?debug_session.Poll {
    const live = arm.zig orelse return null;
    return live.poll;
}

fn readXmlSlice(xml: []const u8, args: []const u8, out: []u8) Error![]const u8 {
    const colon = std.mem.indexOfScalar(u8, args, ':') orelse return copy(out, request_error);
    if (!std.mem.eql(u8, args[0..colon], "target.xml")) return copy(out, request_error);
    const range = args[colon + 1 ..];
    const comma = std.mem.indexOfScalar(u8, range, ',') orelse return copy(out, request_error);
    const off = std.fmt.parseInt(usize, range[0..comma], 16) catch return copy(out, request_error);
    const len = std.fmt.parseInt(usize, range[comma + 1 ..], 16) catch return copy(out, request_error);
    if (out.len == 0) return error.NoSpace;
    if (off >= xml.len) return copy(out, "l");
    const take = @min(xml.len - off, @min(len, out.len - 1));
    out[0] = if (off + take < xml.len) 'm' else 'l';
    @memcpy(out[1 .. 1 + take], xml[off .. off + take]);
    return out[0 .. 1 + take];
}

fn printBuf(out: []u8, comptime fmt: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.bufPrint(out, fmt, args) catch return error.NoSpace;
}

test "MultiArch lists Arm + RV32IMC threads and serves dynamic target.xml per selected core" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);

    var ma: MultiArch = .{ .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [2048]u8 = undefined;

    try std.testing.expectEqualStrings("m1,3", try stub.answer("qfThreadInfo", &out));
    try std.testing.expectEqualStrings("l", try stub.answer("qsThreadInfo", &out));
    try std.testing.expectEqualStrings("QC1", try stub.answer("qC", &out));

    const arm_xml = try stub.answer("qXfer:features:read:target.xml:0,800", &out);
    try std.testing.expect(std.mem.indexOf(u8, arm_xml, "armv8.1-m.main") != null);

    try std.testing.expectEqualStrings("OK", try stub.answer("Hg3", &out));
    try std.testing.expectEqualStrings("QC3", try stub.answer("qC", &out));
    const rv_xml = try stub.answer("qXfer:features:read:target.xml:0,800", &out);
    try std.testing.expect(std.mem.indexOf(u8, rv_xml, "riscv:rv32") != null);
    try std.testing.expect(std.mem.indexOf(u8, rv_xml, "org.gnu.gdb.riscv.cpu") != null);
}

test "MultiArch separates Hg and Hc state and parses multi-action vCont without overflow" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    try rv_ram.loadWords(0x4080_0000, &.{ 0x00A0_0293, 0x0052_8313, 0x0010_0073 });
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);

    var ma: MultiArch = .{ .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [1024]u8 = undefined;

    // Hg1 inspects Arm while Hc3 steps RV32.
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg1", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("Hc3", &out));
    try std.testing.expectEqualStrings("QC1", try stub.answer("qC", &out));
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer("s", &out));
    try std.testing.expectEqual(@as(u32, 10), rv_cpu.readReg(5));
    const arm_g = try stub.answer("g", &out);
    try std.testing.expectEqual(rsp_dispatch.regs.gHexLen(null), arm_g.len);

    // Multi-action vCont picks step action s:3 even when preceded by c:1 and long tail.
    const long_vcont = "vCont;c:1;s:3;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1;t:1";
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer(long_vcont, &out));
    try std.testing.expectEqual(@as(u32, 15), rv_cpu.readReg(6));
}

test "MultiArch supports 3-core m1,2,3, qThreadExtraInfo, Z2 watchpoint, P/G, and X writes" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    try rv_ram.loadWords(0x4080_0000, &.{ 0x0010_0293, 0x0010_0073 });
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);

    var ma: MultiArch = .{ .arm_has_cpu1 = true, .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [1024]u8 = undefined;

    try std.testing.expectEqualStrings("m1,2,3", try stub.answer("qfThreadInfo", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("T3", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("T4", &out));
    const extra = try stub.answer("qThreadExtraInfo,3", &out);
    try std.testing.expect(extra.len > 10);

    try std.testing.expectEqualStrings("OK", try stub.answer("Hg3", &out));
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer("vCont;s:3", &out));
    try std.testing.expectEqual(@as(u32, 1), rv_cpu.readReg(5));

    try std.testing.expectEqualStrings("OK", try stub.answer("P0=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0), rv_cpu.readReg(0));
    try std.testing.expectEqualStrings("OK", try stub.answer("P5=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), rv_cpu.readReg(5));
    try std.testing.expectEqualStrings("OK", try stub.answer("X40800050,2:\xab\xcd", &out));
    try std.testing.expectEqualStrings("abcd", try stub.answer("m40800050,2", &out));

    const rv_g = try stub.answer("g", &out);
    try std.testing.expectEqual(@as(usize, 33 * 8), rv_g.len);
}

test "multi_arch rejects overflowing RV32 memory read and write lengths and clamps qXfer" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [64]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);
    var ma: MultiArch = .{ .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg3", &out));
    const huge_read = if (@sizeOf(usize) == 8) "m40800000,8000000000000000" else "m40800000,80000000";
    try std.testing.expectError(error.NoSpace, stub.answer(huge_read, &out));
    const huge_write = if (@sizeOf(usize) == 8) "M40800000,8000000000000000:" else "M40800000,80000000:";
    try std.testing.expectEqualStrings("E00", try stub.answer(huge_write, &out));

    var small: [17]u8 = undefined;
    const chunk = try readXmlSlice(rv32_target_xml, "target.xml:8,ffffffffffffffff", &small);
    try std.testing.expectEqual(@as(u8, 'm'), chunk[0]);
    try std.testing.expectEqual(@as(usize, 17), chunk.len);
    try std.testing.expectEqualStrings(rv32_target_xml[8..24], chunk[1..]);
}
