//! The folded handler (RA8EMU-833): a core's sampled call stacks over a
//! virtual-time window, for one thread or all, as the `frames;... count`
//! rows --profile-folded writes. A server that samples nothing, an empty
//! window, or a window and thread that take no sample are refused; rows
//! longer than one reply are `too_long`.
const std = @import("std");

const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const served_setup = @import("../served_setup.zig");
const session_server = @import("server.zig");

const Outcome = rpc.Outcome(proto.FoldedText);

pub fn folded(context: *handlers.Context, args: proto.FoldedAsk) Outcome {
    const sess = context.session orelse return refuse(proto.app_codes.no_session);
    if (!sess.hasCore(handlers.core(args.core))) return refuse(handlers.app_codes.no_core);
    const folding = context.folding orelse return refuse(handlers.app_codes.refused);
    if (args.to_ns <= args.from_ns) return refuse(handlers.app_codes.refused);
    const room = @min(context.scratch.len, proto.FoldedText.max_len.text);
    const thread: ?u32 = if (args.thread == proto.all_threads) null else args.thread;
    const core = @backingInt(args.core);
    const text = folding.foldFn(
        folding.context,
        core,
        thread,
        args.from_ns,
        args.to_ns,
        context.scratch[0..room],
    ) catch |err| {
        if (err == error.NoSpaceLeft or err == error.WriteFailed) return refuse(handlers.app_codes.too_long);
        if (err != error.NothingSampled) std.debug.print("serve: folded: {s}\n", .{@errorName(err)});
        return refuse(handlers.app_codes.refused);
    };
    return .{ .ok = .{ .text = text } };
}

pub fn setProfileFolded(context: *handlers.Context, args: proto.ProfileToggleAsk) handlers.Ack {
    const toggle = context.profile_toggle orelse return .{ .err = @fromBackingInt(handlers.app_codes.refused) };
    toggle.setFn(toggle.context, args.enabled != 0, args.every) catch {
        return .{ .err = @fromBackingInt(handlers.app_codes.refused) };
    };
    return .{ .ok = .{ .accepted = 1 } };
}

fn refuse(code: u16) Outcome {
    return .{ .err = @fromBackingInt(@intCast(code)) };
}

const setup = served_setup;
const app_codes = session_server.app_codes;
const stack_samples = ra8_session.stack.samples;
const stack_profile = ra8_session.stack.profile;

const image = "tests/fixtures/dfu/dfu_bootloader.elf";

fn ask(context: anytype, args: proto.FoldedAsk) ![]const u8 {
    return switch (folded(context, args)) {
        .ok => |rows| rows.text,
        .err => |code| if (@backingInt(code) == app_codes.too_long) error.TooLong else error.Refused,
    };
}

fn sampled(opened: *setup.Served) !void {
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    errdefer opened.deinit();
    try opened.sampleStacks(500);
    const session = opened.owner.session();
    session.live.budget = 300_000;
    _ = try session.run(.cpu0, .cont);
}

fn total(rows: []const u8) !u64 {
    var sum: u64 = 0;
    var lines = std.mem.tokenizeScalar(u8, rows, '\n');
    while (lines.next()) |line| {
        sum += try std.fmt.parseInt(u64, line[std.mem.lastIndexOfScalar(u8, line, ' ').? + 1 ..], 10);
    }
    return sum;
}

test "folded is the --profile-folded fold of CPU0's samples" {
    var opened: setup.Served = undefined;
    try sampled(&opened);
    defer opened.deinit();
    const store = &opened.stacks.?.store;
    const owned = opened.owner.image();
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    var scratch: [stack_samples.limits.samples]usize = undefined;
    try stack_samples.fold(store, .{ .core = 0 }, stack_profile.names(&owned), &expected.writer, &scratch);
    const rows = try ask(&opened.context, .{ .core = .cpu0 });
    try std.testing.expectEqualStrings(expected.written(), rows);
    try std.testing.expectEqual(@as(u64, store.count), try total(rows));
}

test "two halves of a window count what the whole window does" {
    var opened: setup.Served = undefined;
    try sampled(&opened);
    defer opened.deinit();
    const store = &opened.stacks.?.store;
    const first = store.at(0).at_ns;
    const last = store.at(store.count - 1).at_ns + 1;
    const middle = first + (last - first) / 2;
    const whole = try total(try ask(&opened.context, .{ .core = .cpu0, .from_ns = first, .to_ns = last }));
    const early = try total(try ask(&opened.context, .{ .core = .cpu0, .from_ns = first, .to_ns = middle }));
    const late = try total(try ask(&opened.context, .{ .core = .cpu0, .from_ns = middle, .to_ns = last }));
    try std.testing.expectEqual(whole, early + late);
    try std.testing.expect(early > 0 and late > 0);
}

test "an empty window, an unknown thread, CPU1 and no sampling are refused" {
    var opened: setup.Served = undefined;
    try sampled(&opened);
    defer opened.deinit();
    try std.testing.expectError(error.Refused, ask(&opened.context, .{ .core = .cpu0, .from_ns = 10, .to_ns = 10 }));
    try std.testing.expectError(
        error.Refused,
        ask(&opened.context, .{ .core = .cpu0, .from_ns = 0xFFFF_FFFF_FFFF_0000 }),
    );
    try std.testing.expectError(error.Refused, ask(&opened.context, .{ .core = .cpu0, .thread = 0x2000_0000 }));
    try std.testing.expectError(error.Refused, ask(&opened.context, .{ .core = .cpu1 }));
    const hook = opened.context.folding;
    opened.context.folding = null;
    defer opened.context.folding = hook;
    try std.testing.expectError(error.Refused, ask(&opened.context, .{ .core = .cpu0 }));
}

test "rows longer than the scratch are too long" {
    var opened: setup.Served = undefined;
    try sampled(&opened);
    defer opened.deinit();
    const scratch = opened.context.scratch;
    opened.context.scratch = scratch[0..8];
    defer opened.context.scratch = scratch;
    try std.testing.expectError(error.TooLong, ask(&opened.context, .{ .core = .cpu0 }));
}

test "set_profile_folded toggles stack sampling at runtime" {
    var opened: setup.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, image, null, null);
    defer opened.deinit();
    try std.testing.expect(opened.stacks == null);
    try std.testing.expect(opened.context.folding == null);
    try std.testing.expect(setProfileFolded(&opened.context, .{ .enabled = 1, .every = 500 }) == .ok);
    try std.testing.expect(opened.stacks != null);
    try std.testing.expect(opened.context.folding != null);
    const session = opened.owner.session();
    session.live.budget = 200_000;
    _ = try session.run(.cpu0, .cont);
    const rows = try ask(&opened.context, .{ .core = .cpu0 });
    try std.testing.expect(rows.len > 0);
    try std.testing.expect(setProfileFolded(&opened.context, .{ .enabled = 0, .every = 0 }) == .ok);
    try std.testing.expect(opened.stacks == null);
    try std.testing.expect(opened.context.folding == null);
    try std.testing.expectError(error.Refused, ask(&opened.context, .{ .core = .cpu0 }));
}

test "folded returns no_session instead of panicking when session is null" {
    var scratch: [64]u8 = undefined;
    var ctx: handlers.Context = .{ .session = null, .scratch = &scratch };
    const outcome = folded(&ctx, .{ .core = .cpu0 });
    try std.testing.expectEqual(proto.app_codes.no_session, @backingInt(outcome.err));
}
