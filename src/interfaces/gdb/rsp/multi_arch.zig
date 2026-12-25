//! GDB Remote Serial Protocol multi-architecture helper (RA8EMU-1469).
//!
//! Coordinates thread/core selection between Armv8.1-M / Armv8-M (`Dispatch`)
//! and the co-simulated ESP32-C6 RISC-V RV32IMC core (`ra8_chip.core.riscv`):
//! - Thread 1: CPU0 Cortex-M85 (`armv8.1-m.main`)
//! - Thread 2: CPU1 Cortex-M33 (`armv8-m.main`, when `arm_has_cpu1` is true)
//! - Thread 3: CO0 ESP32-C6 (`riscv:rv32`)
//!
//! Switching threads via `Hg`/`Hc` or `vCont` dynamically serves the selected
//! architecture's `target.xml` and routes `g`/`G`/`p`/`P`/`m`/`M`/`X`/`Z`/`z`/
//! `s`/`c` to either the Arm `Dispatch` or the RV32IMC CPU + Bus.
const std = @import("std");

const riscv = @import("ra8_chip").core.riscv;
const rsp_dispatch = @import("dispatch.zig");
const test_ram = @import("test_ram.zig");

pub const Error = error{NoSpace};

pub const Arch = enum { armv8_1m, armv8m, rv32imc };

pub const ThreadId = struct {
    pub const arm_cpu0: u32 = 1;
    pub const arm_cpu1: u32 = 2;
    pub const rv32_c6: u32 = 3;
};

pub const rv32_reg_count: usize = 33;
pub const max_breakpoints: usize = 16;

const xfer_prefix = "qXfer:features:read:";
const request_error = "E00";
const memory_error = "E01";
const supported_str = "PacketSize=1000;qXfer:features:read+;vContSupported+";

const rv32_reg_names = [rv32_reg_count][]const u8{
    "zero", "ra", "sp",  "gp",  "tp", "t0", "t1", "t2",
    "fp",   "s1", "a0",  "a1",  "a2", "a3", "a4", "a5",
    "a6",   "a7", "s2",  "s3",  "s4", "s5", "s6", "s7",
    "s8",   "s9", "s10", "s11", "t3", "t4", "t5", "t6",
    "pc",
};

/// Dynamically built GDB target description XML for `riscv:rv32`.
pub const rv32_target_xml: []const u8 = buildRv32Xml();

fn buildRv32Xml() []const u8 {
    comptime {
        var xml: []const u8 = "<?xml version=\"1.0\"?>\n" ++
            "<target version=\"1.0\">\n" ++
            "<architecture>riscv:rv32</architecture>\n" ++
            "<feature name=\"org.gnu.gdb.riscv.cpu\">\n";
        for (rv32_reg_names) |reg| {
            xml = xml ++ "<reg name=\"" ++ reg ++ "\" bitsize=\"32\"/>\n";
        }
        return xml ++ "</feature>\n</target>\n";
    }
}

/// Multi-arch RSP coordinator attached to an Arm `Dispatch` and optional RV32IMC core.
pub const MultiArch = struct {
    arm_has_cpu1: bool = false,
    rv32_cpu: ?*riscv.cpu.Cpu = null,
    rv32_bus: ?riscv.bus.Bus = null,
    selected: u32 = ThreadId.arm_cpu0,
    rv32_breaks: [max_breakpoints]?u32 = @splat(null),
    rv32_run_budget: u32 = 4096,

    pub fn hasRv32(self: MultiArch) bool {
        return self.rv32_cpu != null and self.rv32_bus != null;
    }

    pub fn selectedArch(self: MultiArch) Arch {
        if (self.selected == ThreadId.rv32_c6 and self.hasRv32()) return .rv32imc;
        if (self.selected == ThreadId.arm_cpu1 and self.arm_has_cpu1) return .armv8m;
        return .armv8_1m;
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
        self.selected = tid;
        return true;
    }

    /// Answer one GDB RSP packet, routing to Arm or RV32IMC according to `selected`.
    pub fn answer(self: *MultiArch, arm: rsp_dispatch.Dispatch, request: []const u8, out: []u8) Error![]const u8 {
        if (request.len == 0) return out[0..0];
        if (std.mem.startsWith(u8, request, "qSupported")) return copy(out, supported_str);
        if (std.mem.eql(u8, request, "qfThreadInfo")) return self.threadList(out);
        if (std.mem.eql(u8, request, "qsThreadInfo")) return copy(out, "l");
        if (std.mem.startsWith(u8, request, "qThreadExtraInfo,")) {
            return self.threadExtraInfo(request["qThreadExtraInfo,".len..], out);
        }
        if (std.mem.eql(u8, request, "qC")) return printBuf(out, "QC{x}", .{self.selected});
        if (request[0] == 'H') return self.handleSelect(arm, request, out);
        if (request[0] == 'T') return self.handleAlive(request[1..], out);
        if (std.mem.eql(u8, request, "vCont?")) return copy(out, "vCont;c;s");
        if (std.mem.startsWith(u8, request, "vCont;")) return self.handleVcont(arm, request[6..], out);

        if (self.selectedArch() == .rv32imc) return self.answerRv32(request, out);
        return arm.answer(request, out);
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
        if (!self.selectThread(tid)) return copy(out, request_error);
        if (self.selectedArch() != .rv32imc and arm.zig != null) return arm.answer(req, out);
        return copy(out, "OK");
    }

    fn handleAlive(self: MultiArch, arg: []const u8, out: []u8) Error![]const u8 {
        const tid = std.fmt.parseInt(u32, arg, 16) catch return copy(out, request_error);
        return copy(out, if (self.isAlive(tid)) "OK" else request_error);
    }

    fn handleVcont(self: *MultiArch, arm: rsp_dispatch.Dispatch, actions: []const u8, out: []u8) Error![]const u8 {
        const first = actions[0 .. std.mem.indexOfScalar(u8, actions, ';') orelse actions.len];
        if (first.len == 0) return copy(out, request_error);
        if (std.mem.indexOfScalar(u8, first, ':')) |colon| {
            const tid = std.fmt.parseInt(u32, first[colon + 1 ..], 16) catch return copy(out, request_error);
            if (!self.selectThread(tid)) return copy(out, request_error);
        }
        if (self.selectedArch() != .rv32imc) {
            var full_buf: [64]u8 = undefined;
            const forwarded = std.fmt.bufPrint(&full_buf, "vCont;{s}", .{actions}) catch
                return copy(out, request_error);
            return arm.answer(forwarded, out);
        }
        return switch (first[0]) {
            's', 'S' => self.stepRv32(out),
            'c', 'C' => self.contRv32(out),
            else => copy(out, request_error),
        };
    }

    fn answerRv32(self: *MultiArch, request: []const u8, out: []u8) Error![]const u8 {
        if (std.mem.startsWith(u8, request, xfer_prefix)) {
            return readXmlSlice(rv32_target_xml, request[xfer_prefix.len..], out);
        }
        if (std.mem.eql(u8, request, "qAttached")) return copy(out, "1");
        return switch (request[0]) {
            '?' => printBuf(out, "T05thread:{x};", .{self.selected}),
            'g' => self.readAllRv32Regs(out),
            'G' => self.writeAllRv32Regs(request[1..], out),
            'p' => self.readOneRv32Reg(request[1..], out),
            'P' => self.writeOneRv32Reg(request[1..], out),
            'm' => self.readRv32Mem(request[1..], out),
            'M' => self.writeRv32Mem(request[1..], false, out),
            'X' => self.writeRv32Mem(request[1..], true, out),
            'Z', 'z' => self.rv32Breakpoint(request, out),
            's' => self.stepRv32(out),
            'c' => self.contRv32(out),
            else => out[0..0],
        };
    }

    fn readAllRv32Regs(self: MultiArch, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
        if (rv32_reg_count * 8 > out.len) return error.NoSpace;
        var at: usize = 0;
        for (0..32) |i| {
            writeLeWordHex(out, &at, cpu.readReg(@intCast(i)));
        }
        writeLeWordHex(out, &at, cpu.pc);
        return out[0..at];
    }

    fn writeAllRv32Regs(self: *MultiArch, payload: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
        if (payload.len != rv32_reg_count * 8) return copy(out, request_error);
        for (0..32) |i| {
            const val = parseLeWordHex(payload[i * 8 ..][0..8]) orelse return copy(out, request_error);
            cpu.writeReg(@intCast(i), val);
        }
        cpu.pc = parseLeWordHex(payload[32 * 8 ..][0..8]) orelse return copy(out, request_error);
        return copy(out, "OK");
    }

    fn readOneRv32Reg(self: MultiArch, arg: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
        const reg = std.fmt.parseInt(u32, arg, 16) catch return copy(out, request_error);
        if (reg > 32) return copy(out, request_error);
        if (out.len < 8) return error.NoSpace;
        var at: usize = 0;
        writeLeWordHex(out, &at, if (reg == 32) cpu.pc else cpu.readReg(@intCast(reg)));
        return out[0..8];
    }

    fn writeOneRv32Reg(self: *MultiArch, arg: []const u8, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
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

    fn readRv32Mem(self: MultiArch, arg: []const u8, out: []u8) Error![]const u8 {
        const mem = self.rv32_bus orelse return copy(out, memory_error);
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

    fn writeRv32Mem(self: MultiArch, arg: []const u8, binary: bool, out: []u8) Error![]const u8 {
        const mem = self.rv32_bus orelse return copy(out, memory_error);
        const spec = parseMemWrite(arg) orelse return copy(out, request_error);
        const reply = if (binary) writeMemBinary(mem, spec) else writeMemHex(mem, spec);
        return copy(out, reply);
    }

    fn rv32Breakpoint(self: *MultiArch, req: []const u8, out: []u8) Error![]const u8 {
        if (req.len < 4 or (req[1] != '0' and req[1] != '1') or req[2] != ',') return out[0..0];
        const rest = req[3..];
        const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return copy(out, request_error);
        const addr = std.fmt.parseInt(u32, rest[0..comma], 16) catch return copy(out, request_error);
        if (req[0] == 'Z') return copy(out, if (self.addBreakpoint(addr)) "OK" else request_error);
        self.clearBreakpoint(addr);
        return copy(out, "OK");
    }

    fn addBreakpoint(self: *MultiArch, addr: u32) bool {
        if (self.hasBreakpoint(addr)) return true;
        for (&self.rv32_breaks) |*slot| {
            if (slot.* == null) {
                slot.* = addr;
                return true;
            }
        }
        return false;
    }

    fn clearBreakpoint(self: *MultiArch, addr: u32) void {
        for (&self.rv32_breaks) |*slot| {
            if (slot.* == addr) slot.* = null;
        }
    }

    fn stepRv32(self: *MultiArch, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
        const mem = self.rv32_bus orelse return copy(out, request_error);
        _ = cpu.step(mem);
        return printBuf(out, "T05thread:{x};", .{self.selected});
    }

    fn contRv32(self: *MultiArch, out: []u8) Error![]const u8 {
        const cpu = self.rv32_cpu orelse return copy(out, request_error);
        const mem = self.rv32_bus orelse return copy(out, request_error);
        var steps: u32 = 0;
        while (steps < self.rv32_run_budget) : (steps += 1) {
            const outcome = cpu.step(mem);
            if (outcome == .ebreak or outcome == .halted) break;
            if (self.hasBreakpoint(cpu.pc)) break;
        }
        return printBuf(out, "T05thread:{x};", .{self.selected});
    }

    fn hasBreakpoint(self: MultiArch, pc: u32) bool {
        for (self.rv32_breaks) |bp| {
            if (bp == pc) return true;
        }
        return false;
    }
};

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

fn copy(out: []u8, text: []const u8) Error![]const u8 {
    if (text.len > out.len) return error.NoSpace;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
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

    // Thread 1 serves Armv8.1-M XML.
    const arm_xml = try stub.answer("qXfer:features:read:target.xml:0,800", &out);
    try std.testing.expect(std.mem.indexOf(u8, arm_xml, "armv8.1-m.main") != null);

    // Switch to thread 3 (RV32IMC) -> serves riscv:rv32 XML.
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg3", &out));
    try std.testing.expectEqualStrings("QC3", try stub.answer("qC", &out));
    const rv_xml = try stub.answer("qXfer:features:read:target.xml:0,800", &out);
    try std.testing.expect(std.mem.indexOf(u8, rv_xml, "riscv:rv32") != null);
    try std.testing.expect(std.mem.indexOf(u8, rv_xml, "org.gnu.gdb.riscv.cpu") != null);
}

test "MultiArch reads/writes RV32IMC registers, memory, breakpoints, and steps independently of Arm" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    // addi x5, x0, 10; addi x6, x5, 5; addi x7, x6, 1; ebreak
    try rv_ram.loadWords(0x4080_0000, &.{ 0x00A0_0293, 0x0052_8313, 0x0013_0393, 0x0010_0073 });
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);

    var ma: MultiArch = .{ .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [512]u8 = undefined;

    try std.testing.expectEqualStrings("OK", try stub.answer("Hg3", &out));
    // Single-step RV32IMC -> x5 = 10, pc = 0x4080_0004.
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer("s", &out));
    try std.testing.expectEqualStrings("0a000000", try stub.answer("p5", &out));
    try std.testing.expectEqualStrings("04008040", try stub.answer("p20", &out));

    // Set hardware/software breakpoint at 0x4080_0008 and continue.
    try std.testing.expectEqualStrings("OK", try stub.answer("Z0,40800008,4", &out));
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer("c", &out));
    try std.testing.expectEqual(@as(u32, 15), rv_cpu.readReg(6));
    try std.testing.expectEqual(@as(u32, 0x4080_0008), rv_cpu.pc);

    // Memory write + read on RV32 bus.
    try std.testing.expectEqualStrings("OK", try stub.answer("M40800040,4:efbeadde", &out));
    try std.testing.expectEqualStrings("efbeadde", try stub.answer("m40800040,4", &out));

    // All-register g reply has 33 * 8 = 264 hex chars; Arm g reply still has 17 * 8 = 136 chars.
    const rv_g = try stub.answer("g", &out);
    try std.testing.expectEqual(@as(usize, 33 * 8), rv_g.len);
    try std.testing.expectEqualStrings("OK", try stub.answer("Hg1", &out));
    const arm_g = try stub.answer("g", &out);
    try std.testing.expectEqual(@as(usize, 17 * 8), arm_g.len);
}

test "MultiArch supports 3-core m1,2,3, qThreadExtraInfo, vCont:3, P/G, and X writes" {
    var arm_rig: test_ram.Rig = .{};
    arm_rig.wire();
    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: riscv.bus.SliceRam = .{ .base = 0x4080_0000, .data = &rv_buf };
    try rv_ram.loadWords(0x4080_0000, &.{ 0x0010_0293, 0x0010_0073 }); // addi x5, x0, 1; ebreak
    var rv_cpu: riscv.cpu.Cpu = .{};
    rv_cpu.reset(0x4080_0000);

    var ma: MultiArch = .{ .arm_has_cpu1 = true, .rv32_cpu = &rv_cpu, .rv32_bus = rv_ram.bus() };
    const stub = rsp_dispatch.Dispatch{ .view = arm_rig.view(), .multi_arch = &ma };
    var out: [512]u8 = undefined;

    try std.testing.expectEqualStrings("m1,2,3", try stub.answer("qfThreadInfo", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("T3", &out));
    try std.testing.expectEqualStrings("E00", try stub.answer("T4", &out));
    const extra = try stub.answer("qThreadExtraInfo,3", &out);
    try std.testing.expect(extra.len > 10);

    // vCont;s:3 selects thread 3 and steps RV32IMC directly.
    try std.testing.expectEqualStrings("T05thread:3;", try stub.answer("vCont;s:3", &out));
    try std.testing.expectEqual(@as(u32, 1), rv_cpu.readReg(5));

    // Writing x0 via P0 keeps x0 hardwired to 0; writing P5 updates x5.
    try std.testing.expectEqualStrings("OK", try stub.answer("P0=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0), rv_cpu.readReg(0));
    try std.testing.expectEqualStrings("OK", try stub.answer("P5=78563412", &out));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), rv_cpu.readReg(5));

    // Binary X memory write to RV32 RAM.
    try std.testing.expectEqualStrings("OK", try stub.answer("X40800050,2:\xab\xcd", &out));
    try std.testing.expectEqualStrings("abcd", try stub.answer("m40800050,2", &out));
}

test "multi_arch rejects overflowing RV32 memory read and write lengths" {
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
}

test "multi_arch readXmlSlice clamps huge qXfer window without returning NoSpace" {
    var small: [17]u8 = undefined;
    const chunk = try readXmlSlice(rv32_target_xml, "target.xml:8,ffffffffffffffff", &small);
    try std.testing.expectEqual(@as(u8, 'm'), chunk[0]);
    try std.testing.expectEqual(@as(usize, 17), chunk.len);
    try std.testing.expectEqualStrings(rv32_target_xml[8..24], chunk[1..]);
}
