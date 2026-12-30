//! Comptime capability policy, `mcp_hard_ceiling`, and air-gap proof for MCP.
//!
//! Matches RFC 0001 Rev 2 section 6.2 and RA8EMU-1504 `capabilities.zig` bit-for-bit so
//! `src/interfaces/mcp/` enforces identical capability ceilings locally and when
//! stacked on `catalog.zig`.
const mcp = @import("mcp");
const std = @import("std");

pub const Cap = packed struct(u64) {
    emu_read_core: bool = false,
    emu_read_media: bool = false,
    emu_read_analysis: bool = false,
    emu_speculative_fork: bool = false,
    emu_exec_control: bool = false,
    emu_breakpoints: bool = false,
    emu_state_mutate: bool = false,
    emu_time_travel: bool = false,
    emu_fault_inject: bool = false,
    emu_lifecycle: bool = false,
    emu_state_files: bool = false,
    artifacts_export: bool = false,
    artifacts_import: bool = false,
    workspace_read: bool = false,
    workspace_write: bool = false,
    host_build: bool = false,
    hw_targets_read: bool = false,
    hw_targets_control: bool = false,
    custodian_read: bool = false,
    custodian_admin: bool = false,
    host_shell: bool = false,
    lease_request: bool = false,
    lease_preempt: bool = false,
    admin_audit: bool = false,
    _pad: u40 = 0,

    pub fn bits(self: Cap) u64 {
        return @bitCast(self);
    }

    pub fn fromBits(raw: u64) Cap {
        return @bitCast(raw);
    }

    pub fn intersect(a: Cap, b: Cap) Cap {
        return fromBits(a.bits() & b.bits());
    }

    pub fn unionWith(a: Cap, b: Cap) Cap {
        return fromBits(a.bits() | b.bits());
    }

    pub fn allows(granted: Cap, required: Cap) bool {
        return (granted.bits() & required.bits()) == required.bits();
    }
};

/// Hard air-gap ceiling: permanently clears `host_shell`, `workspace_*`,
/// `host_build`, `hw_targets_*`, `custodian_*`, `emu_state_files`,
/// `artifacts_*`, `lease_preempt`, and `admin_audit`.
pub const mcp_hard_ceiling: Cap = .{
    .emu_read_core = true,
    .emu_read_media = true,
    .emu_read_analysis = true,
    .emu_speculative_fork = true,
    .emu_exec_control = true,
    .emu_breakpoints = true,
    .emu_state_mutate = true,
    .emu_time_travel = true,
    .emu_fault_inject = true,
    .emu_lifecycle = true,
    .lease_request = true,
};

pub const presets = struct {
    pub const mcp_observer: Cap = .{
        .emu_read_core = true,
        .emu_read_media = true,
        .emu_read_analysis = true,
    };

    pub const mcp_analyst: Cap = .{
        .emu_read_core = true,
        .emu_read_media = true,
        .emu_read_analysis = true,
        .emu_speculative_fork = true,
    };

    pub const mcp_sandbox: Cap = .{
        .emu_read_core = true,
        .emu_read_media = true,
        .emu_read_analysis = true,
        .emu_speculative_fork = true,
        .emu_exec_control = true,
        .emu_breakpoints = true,
        .emu_state_mutate = true,
        .emu_time_travel = true,
        .emu_fault_inject = true,
        .emu_lifecycle = true,
        .lease_request = true,
    };
};

pub const ToolEntry = struct {
    name: []const u8,
    required: Cap,
    opcodes: []const u16,
    read_only: bool,
};

/// Normative cap on exposed curated MCP tools (RFC 0001 section 5.1).
pub const max_mcp_tools: usize = 28;

/// Forbidden host-execution / workbench opcode ranges (physically uncompiled).
pub fn isForbiddenOpcode(opcode: u16) bool {
    if (opcode >= 0x01B0 and opcode <= 0x01BF) return true; // shell.*
    if (opcode >= 0x01C0 and opcode <= 0x01CF) return true; // custodian.*
    if (opcode >= 0x0200 and opcode <= 0x02FF) return true; // workspace.*/build.*/project.*/targets.*/artifacts.*
    if (opcode == 0x0118 or opcode == 0x0119 or opcode == 0x011b) return true; // host state files & host camera
    return false;
}

pub fn hasForbiddenName(name: []const u8) bool {
    const forbidden = [_][]const u8{
        "shell",
        "workspace",
        "build",
        "project",
        "targets",
        "custodian",
        "artifacts",
    };
    for (forbidden) |prefix| {
        if (std.mem.indexOf(u8, name, prefix) != null) return true;
    }
    return false;
}

/// Complete curated 28-tool MCP table backed by canonical RPC opcodes.
pub const tool_table = [_]ToolEntry{
    .{
        .name = "ra8_session_info",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{ 0x01A3, 0x01A1, 0x01DD },
        .read_only = true,
    },
    .{
        .name = "ra8_load_elf",
        .required = .{ .emu_lifecycle = true },
        .opcodes = &.{ 0x0100, 0x0124, 0x0125, 0x0126 },
        .read_only = false,
    },
    .{
        .name = "ra8_open_failure_capsule",
        .required = .{ .emu_lifecycle = true },
        .opcodes = &.{0x01DE},
        .read_only = false,
    },
    .{
        .name = "ra8_reset_image",
        .required = .{ .emu_lifecycle = true },
        .opcodes = &.{0x013F},
        .read_only = false,
    },
    .{
        .name = "ra8_lease_manage",
        .required = .{ .lease_request = true },
        .opcodes = &.{ 0x01E0, 0x01E1, 0x01E2, 0x01E3 },
        .read_only = false,
    },
    .{
        .name = "ra8_run",
        .required = .{ .emu_exec_control = true },
        .opcodes = &.{ 0x0101, 0x0103, 0x0117, 0x012B, 0x0110 },
        .read_only = false,
    },
    .{
        .name = "ra8_pause",
        .required = .{ .emu_exec_control = true },
        .opcodes = &.{ 0x0102, 0x0110 },
        .read_only = false,
    },
    .{
        .name = "ra8_step_back",
        .required = .{ .emu_time_travel = true },
        .opcodes = &.{0x01A2},
        .read_only = false,
    },
    .{
        .name = "ra8_seek",
        .required = .{ .emu_time_travel = true },
        .opcodes = &.{0x012C},
        .read_only = false,
    },
    .{
        .name = "ra8_rcont",
        .required = .{ .emu_time_travel = true },
        .opcodes = &.{0x012D},
        .read_only = false,
    },
    .{
        .name = "ra8_points_list",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{0x01D1},
        .read_only = true,
    },
    .{
        .name = "ra8_breakpoint_manage",
        .required = .{ .emu_breakpoints = true },
        .opcodes = &.{ 0x0109, 0x010A, 0x0112, 0x0123, 0x0137 },
        .read_only = false,
    },
    .{
        .name = "ra8_watchpoint_manage",
        .required = .{ .emu_breakpoints = true },
        .opcodes = &.{ 0x010B, 0x010C },
        .read_only = false,
    },
    .{
        .name = "ra8_inspect_core",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{ 0x0105, 0x011D, 0x0128, 0x01D0, 0x01D5 },
        .read_only = true,
    },
    .{
        .name = "ra8_read_memory",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{0x0107},
        .read_only = true,
    },
    .{
        .name = "ra8_search_memory",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{0x01D7},
        .read_only = true,
    },
    .{
        .name = "ra8_disasm_or_decomp",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{ 0x012F, 0x01D3 },
        .read_only = true,
    },
    .{
        .name = "ra8_backtrace_and_locals",
        .required = .{ .emu_read_core = true },
        .opcodes = &.{ 0x0120, 0x0129, 0x012A },
        .read_only = true,
    },
    .{
        .name = "ra8_inspect_system",
        .required = .{ .emu_read_analysis = true },
        .opcodes = &.{ 0x011C, 0x0121, 0x01D4, 0x01D6, 0x01DC },
        .read_only = true,
    },
    .{
        .name = "ra8_speculate_probe",
        .required = .{ .emu_speculative_fork = true },
        .opcodes = &.{ 0x01DA, 0x01DF },
        .read_only = true,
    },
    .{
        .name = "ra8_reverse_watch_bisect",
        .required = .{ .emu_read_analysis = true },
        .opcodes = &.{0x01DB},
        .read_only = true,
    },
    .{
        .name = "ra8_history_diff",
        .required = .{ .emu_read_analysis = true },
        .opcodes = &.{0x013C},
        .read_only = true,
    },
    .{
        .name = "ra8_regression_compare",
        .required = .{ .emu_read_analysis = true },
        .opcodes = &.{0x01D9},
        .read_only = true,
    },
    .{
        .name = "ra8_branch_manage",
        .required = .{ .emu_time_travel = true },
        .opcodes = &.{ 0x0130, 0x0131, 0x0132, 0x013A, 0x01A8 },
        .read_only = false,
    },
    .{
        .name = "ra8_capture_display",
        .required = .{ .emu_read_media = true },
        .opcodes = &.{0x01D2},
        .read_only = true,
    },
    .{
        .name = "ra8_lab_capture",
        .required = .{ .emu_read_media = true },
        .opcodes = &.{ 0x01AB, 0x01AD, 0x01AE, 0x01D8 },
        .read_only = true,
    },
    .{
        .name = "ra8_hardware_mutate",
        .required = .{ .emu_fault_inject = true },
        .opcodes = &.{ 0x0113, 0x0114, 0x0115, 0x0116, 0x011F },
        .read_only = false,
    },
    .{
        .name = "ra8_write_state",
        .required = .{ .emu_state_mutate = true },
        .opcodes = &.{ 0x0106, 0x0108, 0x013D, 0x013E },
        .read_only = false,
    },
};

comptime {
    @setEvalBranchQuota(20_000);
    if (tool_table.len > max_mcp_tools) {
        @compileError("MCP tool count exceeded normative cap of 28");
    }
    for (tool_table) |entry| {
        if (!mcp_hard_ceiling.allows(entry.required)) {
            @compileError("MCP tool requires capability outside mcp_hard_ceiling: " ++ entry.name);
        }
        if (hasForbiddenName(entry.name)) {
            @compileError("MCP tool uses forbidden host/workbench name: " ++ entry.name);
        }
        for (entry.opcodes) |op| {
            if (isForbiddenOpcode(op)) {
                @compileError("MCP tool references forbidden host/workbench opcode: " ++ entry.name);
            }
        }
    }
}

pub fn findToolPolicy(name: []const u8) ?ToolEntry {
    for (tool_table) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub const GuardState = struct {
    effective_caps: Cap,

    pub fn init(requested: Cap, read_only: bool) GuardState {
        var eff = requested.intersect(mcp_hard_ceiling);
        if (read_only) {
            eff = eff.intersect(presets.mcp_observer);
        }
        return .{ .effective_caps = eff };
    }

    pub fn checkTool(self: *const GuardState, tool_name: []const u8) mcp.PolicyDecision {
        const entry = findToolPolicy(tool_name) orelse return .{
            .deny = .{
                .code = mcp.jsonrpc.ErrorCode.FORBIDDEN,
                .message = "Unclassified MCP tool denied fail-closed",
            },
        };
        if (!self.effective_caps.allows(entry.required)) {
            return .{
                .deny = .{
                    .code = mcp.jsonrpc.ErrorCode.FORBIDDEN,
                    .message = "Capability denied by MCP policy ceiling",
                },
            };
        }
        return .allow;
    }

    pub fn hook(self: *GuardState) mcp.BeforeToolCallHook {
        return .{ .userdata = self, .check_fn = checkCallback };
    }

    fn checkCallback(
        raw: ?*anyopaque,
        _: *mcp.RequestContext,
        tool_name: []const u8,
        _: ?std.json.Value,
    ) mcp.PolicyDecision {
        const self: *const GuardState = @ptrCast(@alignCast(raw.?));
        return self.checkTool(tool_name);
    }
};

test "comptime air-gap ceiling and runtime read-only attenuation" {
    try std.testing.expectEqual(@as(usize, 28), tool_table.len);
    for (tool_table) |entry| {
        try std.testing.expect(mcp_hard_ceiling.allows(entry.required));
        try std.testing.expect(!hasForbiddenName(entry.name));
        for (entry.opcodes) |op| {
            try std.testing.expect(!isForbiddenOpcode(op));
        }
    }
    try std.testing.expect(!mcp_hard_ceiling.host_shell);
    try std.testing.expect(!mcp_hard_ceiling.workspace_read);
    try std.testing.expect(!mcp_hard_ceiling.hw_targets_control);
    try std.testing.expect(!mcp_hard_ceiling.custodian_read);
    try std.testing.expect(!mcp_hard_ceiling.lease_preempt);

    // Runtime escalation attempt (passing all bits) is masked by mcp_hard_ceiling.
    const all_bits = Cap.fromBits(std.math.maxInt(u64));
    const guarded = GuardState.init(all_bits, false);
    try std.testing.expectEqual(mcp_hard_ceiling.bits(), guarded.effective_caps.bits());

    // Voluntary --read-only attenuates to observer caps only.
    const ro = GuardState.init(presets.mcp_sandbox, true);
    try std.testing.expect(ro.checkTool("ra8_inspect_core") == .allow);
    try std.testing.expect(ro.checkTool("ra8_write_state") == .deny);
    try std.testing.expect(ro.checkTool("ra8_run") == .deny);
}
