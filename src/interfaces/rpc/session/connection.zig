//! Connection-owned project, build and subscription cleanup.
const std = @import("std");

const build = @import("../build.zig");
const Context = @import("handlers.zig").Context;
const project = @import("../project.zig");
const shell = @import("../shell.zig");
const targets = @import("../targets.zig");

/// Drop every subscription, as a new connection starts with none.
pub fn forget(context: *Context) void {
    if (context.read_only) {
        context.artifact_transfer.drop();
        context.workspace_watches.clear();
        context.chunks.drop();
        clearSession(context);
        return;
    }
    targets.forget(context);
    shell.forget(context);
    context.artifact_transfer.drop();
    project.forget(context);
    build.forget(context);
    context.workspace_watches.clear();
    context.chunks.drop();
    clearSession(context);
}

pub fn clearSession(context: *Context) void {
    context.topics = .{ 0, 0 };
    context.pending = null;
    context.advance_ticket = null;
    context.advance_from_ns = 0;
    context.advance_target_ns = 0;
    context.transport_epoch = 0;
    context.transport_last_emit_ns = 0;
    context.lcd_rate = .{ 0, 0 };
    context.lcd_pending = .{ null, null };
    context.lcd_holds = 0;
    release(context, &context.uart_feed);
    unwatch(context);
    release(context, &context.session_feed);
    release(context, &context.trace_feed);
}

/// Give up the panel feed, and the watch on the panel that came with it.
pub fn unwatch(context: *Context) void {
    if (context.lcd_feed == null) return;
    release(context, &context.lcd_feed);
    if (context.session) |session| if (session.display) |display| display.watch(false);
}

pub fn release(context: *Context, feed: *?usize) void {
    const id = feed.* orelse return;
    if (context.session) |session| session.unsubscribe(id);
    feed.* = null;
}

test "unwatch safely clears lcd_feed when session is already null" {
    var ctx: Context = .{ .scratch = &.{}, .lcd_feed = 3 };
    unwatch(&ctx);
    try std.testing.expectEqual(@as(?usize, null), ctx.lcd_feed);
}
