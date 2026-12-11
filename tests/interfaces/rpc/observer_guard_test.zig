const std = @import("std");

const ra8 = @import("ra8");

const observer_guard = ra8.rpc.session.server;
const proto = ra8.rpc.session.rpc;
const Context = ra8.rpc.session.server.Context;

test "observer route wrapper permits read-only calls and blocks mutating ops with err_read_only" {
    var scratch: [512]u8 = undefined;
    var ctx: Context = .{ .scratch = &scratch, .read_only = true };

    // Compile-time wrapped routes return err_read_only for mutating methods even when session == null.
    inline for (observer_guard.routes) |entry| {
        const id: u16 = entry[0];
        if (id == @backingInt(proto.Method.set_breakpoint)) {
            const out = entry[1](&ctx, .{ .core = .cpu0, .address = 0x1000 });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(out.err));
        }
        if (id == @backingInt(ra8.rpc.custodian_wire.Method.take)) {
            const out = entry[1](&ctx, .{
                .board_id = "b0",
                .duration_seconds = 60,
                .why = "human",
                .halt_preserved_human = 0,
            });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(out.err));
        }
    }

    const overview_id: u16 = @backingInt(ra8.rpc.custodian_wire.Method.overview);
    inline for (observer_guard.routes) |entry| {
        if (entry[0] == overview_id) {
            const out = entry[1](&ctx, .{ .board_id = "" });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(ra8.rpc.custodian_wire.codes.unavailable, @backingInt(out.err));
        }
    }
}
