//! Existing State ownership classification. Typed attachments save arena guest state.
const fields = @import("ra8_board").snapshot.run.fields;

pub fn complete(comptime State: type) bool {
    return fields.complete(State, .{
        "board",
        "cpu0",
        "machine",
        "driver",
        "cpu",
        "pending",
        "chunk",
        "reboot",
        "plugs",
        "faults",
        "bus_miss",
        "bus_tally",
    }, .{
        .{ .name = "allocator", .reason = "Target resource allocator" },
        .{ .name = "bytes", .reason = "Image identity validated before restore" },
        .{ .name = "image", .reason = "Immutable view of retained image bytes" },
        .{ .name = "profile", .reason = "Target configuration validated by memory fabric" },
        .{ .name = "memory", .reason = "Stable bus wiring to saved store and board" },
        .{ .name = "check", .reason = "Stable MPU wiring to saved registers" },
        .{ .name = "sau", .reason = "Stable SAU/IDAU attribution wiring" },

        .{ .name = "watching", .reason = "Debugger bus wiring retained" },
        .{ .name = "decoded", .reason = "Derived cache cleared after restore" },
        .{ .name = "formed", .reason = "Derived blocks cleared after restore" },
        .{ .name = "quiet", .reason = "Derived wake hints invalidated after restore" },
        .{ .name = "loading", .reason = "Target loader bindings and validated image identities" },
        .{ .name = "session", .reason = "Saved core bookkeeping; retained embedding and debugger controls" },
        .{ .name = "transport", .reason = "Debugger control plane rebuilt live after restore" },
        .{
            .name = "plugs_arena",
            .reason = "Target allocator wiring; reachable pointed-to guest objects saved by typed attachments",
        },
        .{ .name = "edge", .reason = "Stable boundary wiring; clocks saved separately" },
        .{ .name = "files", .reason = "Stable snapshot owner bindings" },
        .{ .name = "state_file", .reason = "Host file path and I/O handles" },
        .{
            .name = "nv_mram",
            .reason = "Host nonvolatile extra-MRAM backing handle; rollback policy configured via options.nv_mram_rollback",
        },
        .{ .name = "history", .reason = "Debugger rewind history retained" },
        .{ .name = "landing", .reason = "Input landing adapter wiring (slice 16)" },
        .{ .name = "landing_observer", .reason = "Input landing observer wiring (slice 16)" },
        .{ .name = "recording", .reason = "Debugger undo trail retained" },
        .{ .name = "window", .reason = "Debugger reverse window retained; plants again after a restore" },
        .{ .name = "persistent", .reason = "Host history recorder and checkpoint policy; armed per run" },
        .{ .name = "display", .reason = "Target renderer wiring and host buffers; guest vsync saved on board" },
        .{ .name = "metrics_tracking", .reason = "Host per-core metrics instrumentation retained" },
        .{ .name = "tracer", .reason = "Host trace instrumentation retained" },
        .{ .name = "listener", .reason = "Host trace bus callback wiring" },
        .{ .name = "publisher", .reason = "Host trace event publisher wiring" },
        .{ .name = "module_watch", .reason = "Host module trace publication" },
        .{ .name = "modules", .reason = "Debugger image mappings retained" },
    });
}
