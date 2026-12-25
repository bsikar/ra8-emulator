//! 64-bit capability bitmask, `mcp_hard_ceiling`, role presets, quotas, and
//! topic capability policy (RFC 0001 Rev 2 section 6.2, RA8EMU-1504).
const std = @import("std");

/// Packed 64-bit capability bitmask partitioned into six orthogonal groups.
pub const Cap = packed struct(u64) {
    // Observation
    emu_read_core: bool = false,
    emu_read_media: bool = false,
    emu_read_analysis: bool = false,
    // Speculative execution (zero effect on live session)
    emu_speculative_fork: bool = false,
    // Live control (lease-gated on shared daemons; bypassed on shadow/sandbox)
    emu_exec_control: bool = false,
    emu_breakpoints: bool = false,
    emu_state_mutate: bool = false,
    emu_time_travel: bool = false,
    emu_fault_inject: bool = false,
    emu_lifecycle: bool = false,
    // Persistence
    emu_state_files: bool = false,
    artifacts_export: bool = false,
    artifacts_import: bool = false,
    // Host workbench (NEVER granted to MCP)
    workspace_read: bool = false,
    workspace_write: bool = false,
    host_build: bool = false,
    hw_targets_read: bool = false,
    hw_targets_control: bool = false,
    custodian_read: bool = false,
    custodian_admin: bool = false,
    host_shell: bool = false,
    // Lease & admin
    lease_request: bool = false,
    lease_preempt: bool = false,
    admin_audit: bool = false,
    _pad: u40 = 0,

    pub fn toInt(self: Cap) u64 {
        return @bitCast(self);
    }

    pub fn fromInt(bits: u64) Cap {
        const valid_mask = presets.human_workbench.toInt() | (Cap{ .admin_audit = true }).toInt();
        return @bitCast(bits & valid_mask);
    }

    pub fn contains(self: Cap, required: Cap) bool {
        const req_bits = required.toInt();
        return (self.toInt() & req_bits) == req_bits;
    }

    pub fn intersect(self: Cap, mask: Cap) Cap {
        return @bitCast(self.toInt() & mask.toInt());
    }

    pub fn unionWith(self: Cap, other: Cap) Cap {
        return @bitCast(self.toInt() | other.toInt());
    }

    pub fn isEmpty(self: Cap) bool {
        return self.toInt() == 0;
    }

    /// Map one OAuth 2.1 scope token (`ra8:emu.*`) into its capability bits.
    pub fn fromScope(scope: []const u8) Cap {
        if (std.mem.eql(u8, scope, "ra8:emu.read")) return presets.mcp_observer;
        if (std.mem.eql(u8, scope, "ra8:emu.read.core")) return .{ .emu_read_core = true };
        if (std.mem.eql(u8, scope, "ra8:emu.read.media")) return .{ .emu_read_media = true };
        if (std.mem.eql(u8, scope, "ra8:emu.read.analysis")) return .{ .emu_read_analysis = true };
        if (std.mem.eql(u8, scope, "ra8:emu.speculative")) return .{ .emu_speculative_fork = true };
        if (std.mem.eql(u8, scope, "ra8:emu.debug.lease")) {
            return .{
                .emu_exec_control = true,
                .emu_breakpoints = true,
                .emu_state_mutate = true,
                .emu_time_travel = true,
                .lease_request = true,
            };
        }
        if (std.mem.eql(u8, scope, "ra8:emu.fault")) {
            return .{ .emu_fault_inject = true, .lease_request = true };
        }
        if (std.mem.eql(u8, scope, "ra8:emu.lifecycle")) {
            return .{ .emu_lifecycle = true, .lease_request = true };
        }
        return .{};
    }

    /// Parse space-delimited OAuth scopes into a `Cap` masked by `mcp_hard_ceiling`.
    pub fn fromScopeList(scopes: []const u8) Cap {
        var acc: Cap = .{};
        var it = std.mem.tokenizeScalar(u8, scopes, ' ');
        while (it.next()) |scope| {
            acc = acc.unionWith(fromScope(scope));
        }
        return acc.intersect(mcp_hard_ceiling);
    }
};

/// Unconditional capability ceiling for every MCP entrypoint.
/// Clears host_shell, workspace_*, host_build, hw_targets_*, custodian_*,
/// emu_state_files, artifacts_*, lease_preempt, and admin_audit forever.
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
    };

    pub const mcp_live_debugger: Cap = .{
        .emu_read_core = true,
        .emu_read_media = true,
        .emu_read_analysis = true,
        .emu_speculative_fork = true,
        .emu_exec_control = true,
        .emu_breakpoints = true,
        .emu_state_mutate = true,
        .emu_time_travel = true,
        .lease_request = true,
    };

    pub const mcp_live_fault_lab: Cap = .{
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

    pub const human_workbench: Cap = .{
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
        .emu_state_files = true,
        .artifacts_export = true,
        .artifacts_import = true,
        .workspace_read = true,
        .workspace_write = true,
        .host_build = true,
        .hw_targets_read = true,
        .hw_targets_control = true,
        .custodian_read = true,
        .custodian_admin = true,
        .host_shell = true,
        .lease_request = true,
        .lease_preempt = true,
        .admin_audit = true,
    };

    pub const ci_runner: Cap = .{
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
        .artifacts_export = true,
        .artifacts_import = true,
        .lease_request = true,
    };
};

pub const PrincipalKind = enum {
    human_workbench,
    mcp_sandbox,
    mcp_analyst,
    mcp_observer,
    mcp_live_debugger,
    mcp_live_fault_lab,
    ci_runner,

    pub fn isMcp(self: PrincipalKind) bool {
        return switch (self) {
            .mcp_sandbox, .mcp_analyst, .mcp_observer, .mcp_live_debugger, .mcp_live_fault_lab => true,
            .human_workbench, .ci_runner => false,
        };
    }

    pub fn defaultCaps(self: PrincipalKind) Cap {
        return switch (self) {
            .human_workbench => presets.human_workbench,
            .mcp_sandbox => presets.mcp_sandbox,
            .mcp_analyst => presets.mcp_analyst,
            .mcp_observer => presets.mcp_observer,
            .mcp_live_debugger => presets.mcp_live_debugger,
            .mcp_live_fault_lab => presets.mcp_live_fault_lab,
            .ci_runner => presets.ci_runner,
        };
    }

    pub fn parse(name: []const u8) ?PrincipalKind {
        return std.meta.stringToEnum(PrincipalKind, name);
    }
};

pub const Quotas = struct {
    max_req_per_sec: u32 = 60,
    burst_req: u32 = 120,
    default_run_budget: u64 = 10_000_000,
    max_run_wall_ms: u32 = 5_000,
    max_read_memory_bytes: u32 = 64 * 1024,
    max_read_bytes_per_sec: u32 = 4 * 1024 * 1024,
    max_disasm_insns: u32 = 256,
    max_stack_frames: u32 = 64,
};

pub const Principal = struct {
    id: []const u8 = "local",
    kind: PrincipalKind = .human_workbench,
    caps: Cap = presets.human_workbench,
    quotas: Quotas = .{},
    is_mcp: bool = false,
    on_shadow: bool = false,

    /// Effective capability mask; MCP principals are unconditionally masked by `mcp_hard_ceiling`.
    pub fn effectiveCaps(self: Principal) Cap {
        return if (self.is_mcp or self.kind.isMcp()) self.caps.intersect(mcp_hard_ceiling) else self.caps;
    }

    pub fn bypassesLiveLease(self: Principal) bool {
        return self.on_shadow or self.kind == .mcp_sandbox;
    }
};

pub const AuditLevel = enum { none, meta, full };

pub const RoutePolicy = struct {
    required: Cap,
    needs_live_lease: bool = false,
    allowed_on_shadow: bool = false,
    audit_level: AuditLevel = .meta,
};

/// Required capability to subscribe to an RPC topic ID (enforced inside `subscribe`).
pub fn topicRequiredCap(topic_id: u16) Cap {
    return switch (topic_id) {
        0x0100, 0x0105, 0x0106 => .{ .emu_read_core = true }, // stop, session, transport
        0x0101, 0x0102, 0x0103 => .{ .emu_read_media = true }, // uart, speed, lcd_dirty
        0x0104 => .{ .emu_read_analysis = true }, // trace
        0x0180 => .{ .workspace_read = true }, // workspace.changed_topic
        0x0181, 0x0182 => .{ .host_build = true }, // build.{event,completed}_topic
        0x0183 => .{ .hw_targets_read = true }, // targets.progress_topic
        0x0184, 0x0185 => .{ .host_shell = true }, // shell.{data,exit}_topic
        0x0186 => .{ .custodian_read = true }, // custodian.event_topic
        else => .{ .admin_audit = true }, // fail closed on unknown topics
    };
}

test "mcp_hard_ceiling unconditionally clears all host, persistence, and preempt bits" {
    comptime {
        if (mcp_hard_ceiling.host_shell) @compileError("host_shell must never be in mcp_hard_ceiling");
        if (mcp_hard_ceiling.workspace_read or mcp_hard_ceiling.workspace_write) @compileError("workspace forbidden");
        if (mcp_hard_ceiling.host_build) @compileError("host_build forbidden");
        if (mcp_hard_ceiling.hw_targets_read or mcp_hard_ceiling.hw_targets_control) @compileError("targets forbidden");
        if (mcp_hard_ceiling.custodian_read or mcp_hard_ceiling.custodian_admin) @compileError("custodian forbidden");
        if (mcp_hard_ceiling.emu_state_files) @compileError("emu_state_files forbidden");
        if (mcp_hard_ceiling.artifacts_export or mcp_hard_ceiling.artifacts_import) @compileError("artifacts forbidden");
        if (mcp_hard_ceiling.lease_preempt or mcp_hard_ceiling.admin_audit) @compileError("admin/preempt forbidden");
    }
    const escalated: Principal = .{
        .id = "ai-agent",
        .kind = .mcp_live_debugger,
        .caps = presets.human_workbench,
        .is_mcp = true,
    };
    const eff = escalated.effectiveCaps();
    try std.testing.expect(!eff.host_shell);
    try std.testing.expect(!eff.workspace_read);
    try std.testing.expect(!eff.artifacts_export);
    try std.testing.expect(!eff.hw_targets_read);
    try std.testing.expect(!eff.lease_preempt);
    try std.testing.expect(eff.emu_read_core);
    try std.testing.expect(eff.emu_speculative_fork);
}

test "scope mapping and topicRequiredCap enforce least privilege" {
    const read_only = Cap.fromScopeList("ra8:emu.read ra8:emu.speculative");
    try std.testing.expect(read_only.contains(presets.mcp_analyst));
    try std.testing.expect(!read_only.emu_exec_control);
    try std.testing.expect(!read_only.host_shell);

    try std.testing.expect(!read_only.contains(topicRequiredCap(0x0184))); // shell.data_topic
    try std.testing.expect(!read_only.contains(topicRequiredCap(0x0180))); // workspace.changed_topic
    try std.testing.expect(read_only.contains(topicRequiredCap(0x0100))); // stop
    try std.testing.expect(read_only.contains(topicRequiredCap(0x0101))); // uart
}
