//! Wire codecs, `mcp_meta` descriptors, and packed intervention encoders for
//! canonical RPC superpower routes `0x01D9..0x01DF` (RFC 0001 section 4.2, RA8EMU-1506).
const std = @import("std");

const proto = @import("rpc.zig");

pub const max_blob: usize = proto.max_payload - 256;

// Packed intervention stream used by speculate_probe (0x01DA) & verify_scenario (0x01DF).
pub const InterventionKind = enum(u8) {
    write_register = 1,
    write_memory = 2,
    set_fault = 3,
    clear_fault = 4,
    plug = 5,
    unplug = 6,
    console_input = 7,
};

pub const InterventionOp = union(InterventionKind) {
    write_register: struct { core: proto.Core, reg: proto.Register, value: u32 },
    write_memory: struct { core: proto.Core, address: u32, bytes: []const u8 },
    set_fault: struct { core: proto.Core, spec: []const u8 },
    clear_fault: struct { core: proto.Core, endpoint: []const u8 },
    plug: struct { core: proto.Core, spec: []const u8 },
    unplug: struct { core: proto.Core, endpoint: []const u8 },
    console_input: struct { bytes: []const u8 },
};

pub fn encodeIntervention(w: *std.Io.Writer, op: InterventionOp) !void {
    try w.writeByte(@backingInt(std.meta.activeTag(op)));
    switch (op) {
        .write_register => |x| {
            try w.writeByte(@backingInt(x.core));
            try w.writeByte(@backingInt(x.reg));
            try w.writeInt(u32, x.value, .little);
        },
        .write_memory => |x| {
            try w.writeByte(@backingInt(x.core));
            try w.writeInt(u32, x.address, .little);
            try w.writeInt(u16, @intCast(x.bytes.len), .little);
            try w.writeAll(x.bytes);
        },
        .set_fault => |x| try writeCoreText(w, x.core, x.spec),
        .clear_fault => |x| try writeCoreText(w, x.core, x.endpoint),
        .plug => |x| try writeCoreText(w, x.core, x.spec),
        .unplug => |x| try writeCoreText(w, x.core, x.endpoint),
        .console_input => |x| {
            try w.writeInt(u16, @intCast(x.bytes.len), .little);
            try w.writeAll(x.bytes);
        },
    }
}

fn writeCoreText(w: *std.Io.Writer, core: proto.Core, text: []const u8) !void {
    try w.writeByte(@backingInt(core));
    try w.writeInt(u16, @intCast(text.len), .little);
    try w.writeAll(text);
}

pub const InterventionView = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(self: *InterventionView) !?InterventionOp {
        if (self.at >= self.bytes.len) return null;
        const kind = std.enums.fromInt(InterventionKind, self.bytes[self.at]) orelse return error.BadIntervention;
        self.at += 1;
        return switch (kind) {
            .write_register => try self.readWriteReg(),
            .write_memory => try self.readWriteMem(),
            .set_fault => blk: {
                const ct = try self.readCoreText();
                break :blk .{ .set_fault = .{ .core = ct.core, .spec = ct.text } };
            },
            .clear_fault => blk: {
                const ct = try self.readCoreText();
                break :blk .{ .clear_fault = .{ .core = ct.core, .endpoint = ct.text } };
            },
            .plug => blk: {
                const ct = try self.readCoreText();
                break :blk .{ .plug = .{ .core = ct.core, .spec = ct.text } };
            },
            .unplug => blk: {
                const ct = try self.readCoreText();
                break :blk .{ .unplug = .{ .core = ct.core, .endpoint = ct.text } };
            },
            .console_input => .{ .console_input = .{ .bytes = try self.readLenSlice() } },
        };
    }

    fn readWriteReg(self: *InterventionView) !InterventionOp {
        if (self.at + 6 > self.bytes.len) return error.BadIntervention;
        const b = self.bytes[self.at..];
        const core = std.enums.fromInt(proto.Core, b[0]) orelse return error.BadIntervention;
        const reg = std.enums.fromInt(proto.Register, b[1]) orelse return error.BadIntervention;
        const value = std.mem.readInt(u32, b[2..6], .little);
        self.at += 6;
        return .{ .write_register = .{ .core = core, .reg = reg, .value = value } };
    }

    fn readWriteMem(self: *InterventionView) !InterventionOp {
        if (self.at + 7 > self.bytes.len) return error.BadIntervention;
        const b = self.bytes[self.at..];
        const core = std.enums.fromInt(proto.Core, b[0]) orelse return error.BadIntervention;
        const address = std.mem.readInt(u32, b[1..5], .little);
        const len = std.mem.readInt(u16, b[5..7], .little);
        self.at += 7;
        if (self.at + len > self.bytes.len) return error.BadIntervention;
        const data = self.bytes[self.at..][0..len];
        self.at += len;
        return .{ .write_memory = .{ .core = core, .address = address, .bytes = data } };
    }

    fn readCoreText(self: *InterventionView) !struct { core: proto.Core, text: []const u8 } {
        if (self.at + 1 > self.bytes.len) return error.BadIntervention;
        const core = std.enums.fromInt(proto.Core, self.bytes[self.at]) orelse return error.BadIntervention;
        self.at += 1;
        return .{ .core = core, .text = try self.readLenSlice() };
    }

    fn readLenSlice(self: *InterventionView) ![]const u8 {
        if (self.at + 2 > self.bytes.len) return error.BadIntervention;
        const len = std.mem.readInt(u16, self.bytes[self.at..][0..2], .little);
        self.at += 2;
        if (self.at + len > self.bytes.len) return error.BadIntervention;
        const slice = self.bytes[self.at..][0..len];
        self.at += len;
        return slice;
    }
};

// 0x01D9: regression_compare
pub const RegressionVerdict = enum(u8) { compatible = 0, diverged = 1, structural_diff = 2 };

pub const RegressionCompareAsk = struct {
    core: proto.Core = .cpu0,
    budget_steps: u64 = 10_000,
    candidate_elf: []const u8,
    pub const max_len = .{ .candidate_elf = max_blob };
    pub const mcp_meta = .{
        .description = "Compare candidate ELF against active/recorded session in isolated RAM",
        .fields = .{
            .core = .{ .description = "Core image to compare" },
            .budget_steps = .{ .description = "Step budget for isolated replay comparison" },
            .candidate_elf = .{ .description = "Candidate ELF32 image bytes" },
        },
    };
};

pub const RegressionCompareReply = struct {
    verdict: RegressionVerdict,
    diverging_checkpoint: u32,
    pc_expected: u32,
    pc_actual: u32,
    added_symbols: u32,
    removed_symbols: u32,
    changed_symbols: u32,
    detail: []const u8,
    pub const max_len = .{ .detail = 8192 };
};

// 0x01DA: speculate_probe
pub const SpeculateProbeAsk = struct {
    core: proto.Core = .cpu0,
    budget_steps: u64 = 1000,
    capture_display: u8 = 0,
    interventions: []const u8 = "",
    pub const max_len = .{ .interventions = 32_768 };
    pub const mcp_meta = .{
        .description = "Atomic CoW what-if probe: fork shadow, apply interventions, run, diff, discard",
        .fields = .{
            .core = .{ .description = "Target core" },
            .budget_steps = .{ .description = "Mandatory finite instruction budget (1..10_000_000)" },
            .capture_display = .{ .description = "1 to capture final display PNG from shadow" },
            .interventions = .{ .description = "Packed intervention ops (reg/mem/fault/plug/input)" },
        },
    };
};

pub const SpeculateProbeReply = struct {
    stop_reason: proto.StopReason,
    pc: u32,
    steps_run: u64,
    virtual_ns_delta: u64,
    cfsr: u32,
    hfsr: u32,
    parent_digest: []const u8,
    shadow_digest: []const u8,
    state_changed: u8,
    uart_delta: []const u8,
    display_png: []const u8,
    pub const max_len = .{
        .parent_digest = 16,
        .shadow_digest = 16,
        .uart_delta = 16_384,
        .display_png = 262_144,
    };
};

// 0x01DB: reverse_watch_bisect
pub const ReverseWatchBisectAsk = struct {
    core: proto.Core = .cpu0,
    address: u32,
    length: u32 = 4,
    max_steps: u64 = 10_000,
    pub const mcp_meta = .{
        .description = "Dirty-page accelerated reverse mutation search without moving live cursor",
        .fields = .{
            .core = .{ .description = "Target core" },
            .address = .{ .description = "Watched address", .format = .hex_or_u32 },
            .length = .{ .description = "Watched byte width (1..64)" },
            .max_steps = .{ .description = "Maximum rewind/replay step budget" },
        },
    };
};

pub const ReverseWatchBisectReply = struct {
    found: u8,
    pc: u32,
    virtual_ns: u64,
    old_value: u32,
    new_value: u32,
    detail: []const u8,
    pub const max_len = .{ .detail = 2048 };
};

// 0x01DC: dual_core_sync_status
pub const DualCoreSyncAsk = struct {
    pub const mcp_meta = .{
        .description = "Lockstep M85 (cpu0) + M33 (cpu1) execution, wait/park, IPC, and shared-SRAM status",
        .fields = .{},
    };
};

pub const DualCoreSyncReply = struct {
    has_cpu1: u8,
    cpu0_pc: u32,
    cpu1_pc: u32,
    cpu0_waiting: u8,
    cpu1_waiting: u8,
    cpu1_held: u8,
    cpu0_retired: u64,
    cpu1_retired: u64,
    ipc_pending_0to1: u32,
    ipc_pending_1to0: u32,
    shared_sram_pages: u32,
    detail: []const u8,
    pub const max_len = .{ .detail = 2048 };
};

// 0x01DD: session_timeline_summary
pub const TimelineSummaryAsk = struct {
    max_events: u16 = 16,
    pub const mcp_meta = .{
        .description = "Compact <500-token situational summary of branches, time range, frames, and events",
        .fields = .{ .max_events = .{ .description = "Maximum recent milestone events to summarize" } },
    };
};

pub const TimelineSummaryReply = struct {
    current_branch: u32,
    branch_count: u16,
    start_ns: u64,
    end_ns: u64,
    current_ns: u64,
    checkpoint_count: u32,
    frame_count: u32,
    summary: []const u8,
    pub const max_len = .{ .summary = 4096 };
};

// 0x01DE: open_failure_capsule
pub const OpenFailureCapsuleAsk = struct {
    bundle_bytes: []const u8,
    pub const max_len = .{ .bundle_bytes = max_blob };
    pub const mcp_meta = .{
        .description = "Mount an RFC 0002 .ra8bundle CI failure capsule primed at crash cycle with rewind armed",
        .fields = .{ .bundle_bytes = .{ .description = "Raw .ra8bundle archive bytes" } },
    };
};

pub const OpenFailureCapsuleReply = struct {
    accepted: u8,
    core_count: u8,
    pc: u32,
    virtual_ns: u64,
    has_recording: u8,
    part: []const u8,
    pub const max_len = .{ .part = 64 };
};

// 0x01DF: verify_scenario
pub const VerifyScenarioAsk = struct {
    budget_steps: u64 = 5000,
    expect_uart: []const u8 = "",
    forbid_uart: []const u8 = "",
    max_faults: u32 = 0,
    interventions: []const u8 = "",
    pub const max_len = .{ .expect_uart = 512, .forbid_uart = 512, .interventions = 32_768 };
    pub const mcp_meta = .{
        .description = "Run declarative verification scenario with optional fault schedule in isolated CoW shadow",
        .fields = .{
            .budget_steps = .{ .description = "Mandatory finite instruction budget (1..10_000_000)" },
            .expect_uart = .{ .description = "Optional substring required in captured UART output" },
            .forbid_uart = .{ .description = "Optional forbidden substring in captured UART output" },
            .max_faults = .{ .description = "Maximum allowed hardware faults (default 0)" },
            .interventions = .{ .description = "Packed fault/plug/reg/mem/input schedule" },
        },
    };
};

pub const VerifyScenarioReply = struct {
    passed: u8,
    stop_reason: proto.StopReason,
    fault_count: u32,
    steps_run: u64,
    virtual_ns: u64,
    uart_out: []const u8,
    verdict: []const u8,
    pub const max_len = .{ .uart_out = 16_384, .verdict = 2048 };
};

test "ext_wire_analysis Intervention encode and decode round-trip" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try encodeIntervention(&w, .{ .write_register = .{ .core = .cpu0, .reg = .r0, .value = 0x1234_5678 } });
    try encodeIntervention(&w, .{ .write_memory = .{ .core = .cpu0, .address = 0x2200_0000, .bytes = "HI" } });
    try encodeIntervention(&w, .{ .set_fault = .{ .core = .cpu0, .spec = "max17048@i2c:riic@0x36=disconnected" } });
    try encodeIntervention(&w, .{ .console_input = .{ .bytes = "go\n" } });

    var view: InterventionView = .{ .bytes = w.buffered() };
    const op1 = (try view.next()).?;
    try std.testing.expectEqual(@as(u32, 0x1234_5678), op1.write_register.value);
    const op2 = (try view.next()).?;
    try std.testing.expectEqualStrings("HI", op2.write_memory.bytes);
    const op3 = (try view.next()).?;
    try std.testing.expectEqualStrings("max17048@i2c:riic@0x36=disconnected", op3.set_fault.spec);
    const op4 = (try view.next()).?;
    try std.testing.expectEqualStrings("go\n", op4.console_input.bytes);
    try std.testing.expect((try view.next()) == null);

    var wire_buf: [512]u8 = undefined;
    const enc = try proto.encode(SpeculateProbeAsk, .{ .core = .cpu0, .budget_steps = 500 }, &wire_buf);
    const dec = try proto.decode(SpeculateProbeAsk, enc);
    try std.testing.expectEqual(@as(u64, 500), dec.budget_steps);
}
