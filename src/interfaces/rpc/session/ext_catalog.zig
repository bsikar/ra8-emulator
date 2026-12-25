//! Comptime catalog and route dispatch table for the 16 canonical RPC
//! superpower routes (`0x01D0..0x01DF`) plus canonical MCP `disasm` (`0x012F`)
//! projection metadata (RFC 0001 section 4.1-4.2, RA8EMU-1506).
//!
//! Policy types (`Cap`, `AuditLevel`, `RoutePolicy`, `RouteSpec`) match
//! `RA8EMU-1504` (`catalog.zig` / `capabilities.zig`) for drop-in composition.
const std = @import("std");

const ext_analysis = @import("ext_analysis.zig");
const ext_core = @import("ext_core.zig");
const ext_inspect = @import("ext_inspect.zig");
const ext_speculate = @import("ext_speculate.zig");
const ext_wire = @import("ext_wire.zig");
const ext_wire_a = @import("ext_wire_analysis.zig");
const lifecycle = @import("lifecycle.zig");
const proto = @import("rpc.zig");
const session_disasm = @import("disasm.zig");

pub const AuditLevel = enum { none, meta, full };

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
};

pub const RoutePolicy = struct {
    required: Cap,
    needs_live_lease: bool = false,
    allowed_on_shadow: bool = false,
    audit_level: AuditLevel = .meta,
};

pub fn RouteSpec(comptime Handler: type) type {
    return struct {
        id: u16,
        name: []const u8,
        policy: RoutePolicy,
        mcp_expose: bool = false,
        summary: []const u8,
        handler: Handler,
        view_decoder: ?type = null,
    };
}

pub fn route(
    comptime id: u16,
    comptime name: []const u8,
    comptime policy: RoutePolicy,
    comptime mcp_expose: bool,
    comptime summary: []const u8,
    comptime handler: anytype,
    comptime view_decoder: ?type,
) RouteSpec(@TypeOf(handler)) {
    return .{
        .id = id,
        .name = name,
        .policy = policy,
        .mcp_expose = mcp_expose,
        .summary = summary,
        .handler = handler,
        .view_decoder = view_decoder,
    };
}

const M = proto.Method;

/// Canonical MCP disassembly projection (`0x012F`, keeping legacy `0x01A0` off MCP).
pub const canonical_disasm_spec = route(
    @backingInt(M.disasm),
    "disasm",
    .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
    true,
    "Bounded annotated disassembly at address or PC",
    lifecycle.guard(.disasm, session_disasm.disasm),
    null,
);

/// All 16 canonical superpower routes (`0x01D0..0x01DF`).
pub const specs = .{
    route(
        @backingInt(M.read_registers_batch),
        "read_registers_batch",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Read core, FPU, MVE, and security/fault registers in one RTT",
        lifecycle.guard(.read_registers_batch, ext_core.readRegistersBatch),
        null,
    ),
    route(
        @backingInt(M.list_points),
        "list_points",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "List active breakpoints, deferred named breakpoints, and watchpoints",
        lifecycle.guard(.list_points, ext_core.listPoints),
        ext_wire.PointsView,
    ),
    route(
        @backingInt(M.display_snapshot),
        "display_snapshot",
        .{ .required = .{ .emu_read_media = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Capture the current virtual display framebuffer as PNG or RGBA8888",
        lifecycle.guard(.display_snapshot, ext_inspect.displaySnapshot),
        null,
    ),
    route(
        @backingInt(M.decomp_function),
        "decomp_function",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Function-level CFG reconstruction and pseudocode-lite decompilation",
        lifecycle.guard(.decomp_function, ext_inspect.decompFunction),
        null,
    ),
    route(
        @backingInt(M.rtos_snapshot),
        "rtos_snapshot",
        .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Snapshot ThreadX threads and loaded TXM modules",
        lifecycle.guard(.rtos_snapshot, ext_inspect.rtosSnapshot),
        null,
    ),
    route(
        @backingInt(M.fault_report),
        "fault_report",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Structured SCB, MPU, SAU, ECC, WDT, POEG, and stacked frame fault report",
        lifecycle.guard(.fault_report, ext_core.faultReport),
        null,
    ),
    route(
        @backingInt(M.symbols_query),
        "symbols_query",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Query ELF symbols by prefix/substring or covering address",
        lifecycle.guard(.symbols_query, ext_core.symbolsQuery),
        ext_wire.SymbolsView,
    ),
    route(
        @backingInt(M.memory_search),
        "memory_search",
        .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Bounded server-side byte pattern search across guest memory",
        lifecycle.guard(.memory_search, ext_core.memorySearch),
        ext_wire.MemoryHitsView,
    ),
    route(
        @backingInt(M.uart_tail),
        "uart_tail",
        .{ .required = .{ .emu_read_media = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Cursor-based read of buffered UART/SCI/ITM console output",
        lifecycle.guard(.uart_tail, ext_inspect.uartTail),
        null,
    ),
    route(
        @backingInt(M.regression_compare),
        "regression_compare",
        .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .meta },
        true,
        "Compare candidate ELF against active session in isolated RAM",
        lifecycle.guard(.regression_compare, ext_analysis.regressionCompare),
        null,
    ),
    route(
        @backingInt(M.speculate_probe),
        "speculate_probe",
        .{ .required = .{ .emu_speculative_fork = true }, .allowed_on_shadow = true, .audit_level = .full },
        true,
        "Atomic CoW what-if sandbox via ShadowPool (auto-discards shadow)",
        lifecycle.guard(.speculate_probe, ext_speculate.speculateProbe),
        ext_wire_a.InterventionView,
    ),
    route(
        @backingInt(M.reverse_watch_bisect),
        "reverse_watch_bisect",
        .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .meta },
        true,
        "Reverse mutation bisect over recorded frames without moving live cursor",
        lifecycle.guard(.reverse_watch_bisect, ext_analysis.reverseWatchBisect),
        null,
    ),
    route(
        @backingInt(M.dual_core_sync_status),
        "dual_core_sync_status",
        .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Lockstep M85 + M33 execution, wait/park, IPC, and shared-SRAM status",
        lifecycle.guard(.dual_core_sync_status, ext_analysis.dualCoreSyncStatus),
        null,
    ),
    route(
        @backingInt(M.session_timeline_summary),
        "session_timeline_summary",
        .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .none },
        true,
        "Compact <500-token situational summary of branches, time range, and frames",
        lifecycle.guard(.session_timeline_summary, ext_analysis.sessionTimelineSummary),
        null,
    ),
    route(
        @backingInt(M.open_failure_capsule),
        "open_failure_capsule",
        .{
            .required = .{ .emu_lifecycle = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
            .audit_level = .full,
        },
        true,
        "Mount an RFC 0002 .ra8bundle CI failure capsule primed at crash cycle",
        lifecycle.guard(.open_failure_capsule, ext_analysis.openFailureCapsule),
        null,
    ),
    route(
        @backingInt(M.verify_scenario),
        "verify_scenario",
        .{ .required = .{ .emu_speculative_fork = true }, .allowed_on_shadow = true, .audit_level = .full },
        true,
        "Run declarative scenario with fault schedule in isolated CoW shadow",
        lifecycle.guard(.verify_scenario, ext_speculate.verifyScenario),
        ext_wire_a.InterventionView,
    ),
};

comptime {
    if (specs.len != 16) @compileError("expected exactly 16 canonical superpower routes (0x01D0..0x01DF)");
    for (specs, 0..) |entry, i| {
        if (entry.id != 0x01D0 + i) @compileError("superpower opcode mismatch in ext_catalog.specs");
    }
}

/// Dispatch tuple `{ id, handler }` derived at comptime for `server.zig`.
pub const dispatch_routes = .{
    .{ specs[0].id, specs[0].handler },
    .{ specs[1].id, specs[1].handler },
    .{ specs[2].id, specs[2].handler },
    .{ specs[3].id, specs[3].handler },
    .{ specs[4].id, specs[4].handler },
    .{ specs[5].id, specs[5].handler },
    .{ specs[6].id, specs[6].handler },
    .{ specs[7].id, specs[7].handler },
    .{ specs[8].id, specs[8].handler },
    .{ specs[9].id, specs[9].handler },
    .{ specs[10].id, specs[10].handler },
    .{ specs[11].id, specs[11].handler },
    .{ specs[12].id, specs[12].handler },
    .{ specs[13].id, specs[13].handler },
    .{ specs[14].id, specs[14].handler },
    .{ specs[15].id, specs[15].handler },
};

test "ext_catalog covers all 16 opcodes 0x01D0..0x01DF and canonical disasm 0x012F" {
    try std.testing.expectEqual(@as(usize, 16), specs.len);
    try std.testing.expectEqual(@as(u16, 0x012F), canonical_disasm_spec.id);
    try std.testing.expect(canonical_disasm_spec.mcp_expose);
    inline for (specs, 0..) |entry, i| {
        try std.testing.expectEqual(@as(u16, @intCast(0x01D0 + i)), entry.id);
        try std.testing.expect(entry.mcp_expose);
    }
}
