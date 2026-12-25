//! Comptime route guard enforcing server-side read-only Observer restrictions.
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");

/// True if RPC method opcode `id` is safe to call from a read-only Observer.
pub fn isReadOnlyMethod(id: u16) bool {
    return switch (id) {
        0x0105, // read_register
        0x0107, // read_memory
        0x010d, // subscribe
        0x010e, // unsubscribe
        0x010f, // now
        0x011a, // list_parts
        0x011c, // map
        0x011d, // stack
        0x011e, // rtc
        0x0120, // backtrace
        0x0121, // periph
        0x0122, // folded
        0x0127, // board_parts
        0x0128, // source_line
        0x0129, // locals
        0x012a, // locals_at
        0x012e, // metrics
        0x012f, // disasm
        0x0130, // branch_list
        0x0135, // branch_status
        0x0139, // nav_query
        0x013b, // frame_status
        0x013c, // diff
        0x0140, // workspace.list
        0x0141, // workspace.stat
        0x0142, // workspace.read
        0x0148, // workspace.info
        0x0149, // workspace.list_workspaces
        0x014c, // workspace.tree
        0x0150, // workspace.meta
        0x0151, // workspace.read_text
        0x0152, // workspace.search
        0x0161, // build.status
        0x0180, // artifacts.export_begin
        0x0181, // artifacts.export_read
        0x0190, // targets.list
        0x01a0, // disassemble
        0x01a1, // list_cores
        0x01a3, // session_status
        0x01a9, // rewind_viewport_query
        0x01ab, // coverage_snapshot
        0x01ad, // lab_logic_snapshot
        0x01ae, // lab_audio_poll
        0x01c0, // custodian.overview
        0x01d0, // read_registers_batch
        0x01d1, // list_points
        0x01d2, // display_snapshot
        0x01d3, // decomp_function
        0x01d4, // rtos_snapshot
        0x01d5, // fault_report
        0x01d6, // symbols_query
        0x01d7, // memory_search
        0x01d8, // uart_tail
        0x01d9, // regression_compare
        0x01db, // reverse_watch_bisect
        0x01dc, // dual_core_sync_status
        0x01dd, // session_timeline_summary
        => true,
        else => false,
    };
}

/// Wraps every `{ method_id, handler }` pair in `raw_routes` with Observer enforcement.
pub fn wrapAll(comptime raw_routes: anytype) WrappedTuple(@TypeOf(raw_routes), raw_routes) {
    @setEvalBranchQuota(60_000);
    var out: WrappedTuple(@TypeOf(raw_routes), raw_routes) = undefined;
    inline for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        out[i] = .{ id, wrapHandler(id, entry[1]) };
    }
    return out;
}

fn wrapHandler(comptime method_id: u16, comptime handler: anytype) @TypeOf(handler) {
    if (isReadOnlyMethod(method_id)) return handler;
    const info = @typeInfo(@TypeOf(handler)).@"fn";
    return struct {
        fn call(context: *handlers.Context, args: info.param_types[1].?) info.return_type.? {
            if (context.read_only) {
                return .{ .err = @fromBackingInt(proto.app_codes.err_read_only) };
            }
            return handler(context, args);
        }
    }.call;
}

fn WrappedTuple(comptime T: type, comptime raw_routes: T) type {
    @setEvalBranchQuota(60_000);
    var fields: [raw_routes.len]type = undefined;
    for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        fields[i] = @TypeOf(.{ id, wrapHandler(id, entry[1]) });
    }
    return @Tuple(&fields);
}
