//! Inventory, reservations, verified ELF/receipt flashing, and streamed
//! progress events sharing one host registry across connections.
const std = @import("std");

const Ack = @import("session/rpc.zig").Ack;
const Context = @import("session/handlers.zig").Context;
const model = @import("ra8_host").targets;
const ra8_host = @import("ra8_host");
const rpc = @import("ra8_rpc_wire");
const session_rpc = @import("session/rpc.zig");
const session_server = @import("session/server.zig");
const wire = @import("targets_wire.zig");

pub const routes = .{
    .{ @backingInt(wire.Method.list), list },
    .{ @backingInt(wire.Method.reserve), reserve },
    .{ @backingInt(wire.Method.release), release },
    .{ @backingInt(wire.Method.perform), perform },
    .{ @backingInt(wire.Method.flash_begin), flashBegin },
    .{ @backingInt(wire.Method.flash_chunk), flashChunk },
    .{ @backingInt(wire.Method.flash_commit), flashCommit },
    .{ @backingInt(wire.Method.flash_receipt), flashReceipt },
};

pub fn list(context: *Context, _: struct {}) rpc.Outcome(wire.Text) {
    const registry = context.targets orelse return refuse(wire.Text, error.Unavailable);
    registry.refresh();
    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, wire.max_json)]);
    out.writeByte('[') catch |err| return refuse(wire.Text, err);
    var first = true;
    for (registry.entries) |slot| {
        const entry = slot orelse continue;
        if (!first) out.writeByte(',') catch |err| return refuse(wire.Text, err);
        first = false;
        std.json.Stringify.value(.{
            .target = entry.target,
            .generation = entry.generation,
            .reserved = entry.owner != null,
        }, .{}, &out) catch |err| return refuse(wire.Text, err);
    }
    out.writeByte(']') catch |err| return refuse(wire.Text, err);
    return .{ .ok = .{ .json = out.buffered() } };
}

pub fn reserve(context: *Context, args: wire.Selection) rpc.Outcome(Ack) {
    const registry = context.targets orelse return refuse(Ack, error.Unavailable);
    registry.reserve(context, selection(args)) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn release(context: *Context, _: struct {}) rpc.Outcome(Ack) {
    forget(context);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn perform(context: *Context, args: wire.Perform) rpc.Outcome(wire.Text) {
    const registry = context.targets orelse return refuse(wire.Text, error.Unavailable);
    const json = registry.perform(context, selection(args), args.action, context.scratch) catch |err|
        return refuse(wire.Text, err);
    if (json.len > wire.max_json) return refuse(wire.Text, error.TooLarge);
    context.target_flash.progress.push(@tagName(args.action), json);
    return .{ .ok = .{ .json = json } };
}

pub fn flashBegin(context: *Context, args: wire.FlashBegin) rpc.Outcome(Ack) {
    if (context.targets == null) return refuse(Ack, error.Unavailable);
    const gpa = context.gpa orelse return refuse(Ack, error.Unavailable);
    if (args.total_len == 0 or args.total_len > wire.max_flash_elf) return refuse(Ack, error.InvalidElf);
    context.target_flash.chunks.begin(gpa, args.total_len, args.checksum) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn flashChunk(context: *Context, args: wire.FlashChunk) rpc.Outcome(Ack) {
    if (context.targets == null) return refuse(Ack, error.Unavailable);
    context.target_flash.chunks.chunk(args.offset, args.bytes) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn flashCommit(context: *Context, args: wire.FlashCommit) rpc.Outcome(wire.Text) {
    const gpa = context.gpa orelse return refuse(wire.Text, error.Unavailable);
    const elf = context.target_flash.chunks.end() catch |err| return refuse(wire.Text, err);
    defer gpa.free(elf);
    return executeFlash(context, selection(args), elf, args.reset != 0, args.uart != 0);
}

pub fn flashReceipt(context: *Context, args: wire.FlashReceipt) rpc.Outcome(wire.Text) {
    if (context.targets == null) return refuse(wire.Text, error.Unavailable);
    const project = context.project orelse return refuse(wire.Text, error.Unavailable);
    const parsed = project.parsed orelse return refuse(wire.Text, error.ProjectNotOpen);
    if (!std.mem.eql(u8, parsed.value.target, args.board_id)) {
        return refuse(wire.Text, error.TargetProfileMismatch);
    }
    const elf = project.load(args.receipt) catch |err| return refuse(wire.Text, err);
    defer project.allocator.free(elf);
    return executeFlash(context, selection(args), elf, args.reset != 0, args.uart != 0);
}

fn executeFlash(
    context: *Context,
    sel: model.Selection,
    elf: []const u8,
    do_reset: bool,
    do_uart: bool,
) rpc.Outcome(wire.Text) {
    const registry = context.targets orelse return refuse(wire.Text, error.Unavailable);
    var flash_buf: [2048]u8 = undefined;
    const flash_json = registry.flash(context, sel, elf, &flash_buf) catch |err| return refuse(wire.Text, err);
    context.target_flash.progress.push("flash", flash_json);

    var reset_buf: [1024]u8 = undefined;
    const reset_json: ?[]const u8 = if (do_reset) blk: {
        const res = registry.perform(context, sel, .reset, &reset_buf) catch |err| return refuse(wire.Text, err);
        context.target_flash.progress.push("reset", res);
        break :blk res;
    } else null;

    var uart_buf: [4096]u8 = undefined;
    const uart_json: ?[]const u8 = if (do_uart) blk: {
        const cap = registry.perform(context, sel, .uart, &uart_buf) catch |err| return refuse(wire.Text, err);
        context.target_flash.progress.push("uart", cap);
        break :blk cap;
    } else null;

    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, wire.max_json)]);
    out.print("{{\"flash\":{s},\"reset\":{s},\"uart\":{s}}}", .{
        flash_json,
        reset_json orelse "null",
        uart_json orelse "null",
    }) catch |err| return refuse(wire.Text, err);
    return .{ .ok = .{ .json = out.buffered() } };
}

pub fn pump(context: *Context, server: anytype, tx: []u8) !void {
    for (0..8) |_| {
        const item = context.target_flash.progress.pop() orelse return;
        try server.emit(
            wire.Progress,
            wire.progress_topic,
            .{
                .sequence = item.sequence,
                .stage = item.stage[0..item.stage_len],
                .json = item.json[0..item.json_len],
            },
            tx,
        );
    }
}

pub fn forget(context: *Context) void {
    context.target_flash.reset();
    if (context.targets) |registry| registry.release(context);
}

fn selection(args: anytype) model.Selection {
    return .{
        .host_id = args.host_id,
        .probe_id = args.probe_id,
        .board_id = args.board_id,
        .generation = args.generation,
        .disambiguation = args.disambiguation,
    };
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code = switch (err) {
        error.Unavailable => wire.codes.unavailable,
        error.StaleSelection, error.StaleLease, error.Disconnected => wire.codes.stale,
        error.AmbiguousIdentity => wire.codes.ambiguous,
        error.TargetBusy, error.AlreadyReserved => wire.codes.busy,
        error.NotReserved => wire.codes.ownership,
        error.Unsupported => wire.codes.unsupported,
        error.CustodianUnavailable => wire.codes.custodian,
        error.BadArgs,
        error.BadChecksum,
        error.NotElf,
        error.InvalidElf,
        error.UnsupportedElfTarget,
        error.EmptyLoadImage,
        error.TooManySegments,
        error.InvalidFlashWindow,
        error.AddressOutOfRange,
        error.TargetProfileMismatch,
        error.ProjectNotOpen,
        error.InvalidBuildReceipt,
        error.SourceChanged,
        error.ArtifactChanged,
        error.ProjectConfigChanged,
        error.StaleBuildSelection,
        => wire.codes.invalid_artifact,
        else => wire.codes.failed,
    };
    return .{ .err = @fromBackingInt(code) };
}

const TestTargetLog = struct {
    calls: usize = 0,
    fail: bool = false,
    fn perform(context: *anyopaque, _: ra8_host.targets.Action, _: []u8) ![]const u8 {
        const self: *TestTargetLog = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.fail) return error.AgentDisconnected;
        return "{\"ok\":true}";
    }
    fn provider(self: *TestTargetLog) ra8_host.targets.Provider {
        return .{ .context = self, .performFn = TestTargetLog.perform };
    }
};

fn testDescriptor(board: []const u8, probe: []const u8) ra8_host.targets.Descriptor {
    return .{
        .managed = false,
        .operations = &.{ .registers, .halt, .step, .@"resume" },
        .host_id = "fixture-host",
        .probe_id = probe,
        .board_id = board,
        .transport = "rsp",
        .vendor = "fixture",
        .model = "same-model",
        .identity_verified = true,
        .capabilities = .{ .hardware_debug = true },
    };
}

const served = session_server;
const proto = session_rpc;

// Exercise the public framed server, including connection cleanup and codec bounds.
test "target RPC frames list reserve operate and release only their own connection" {
    var registry: ra8_host.targets.Registry = .{};
    var a: TestTargetLog = .{};
    var b: TestTargetLog = .{};
    const gen = try registry.add(testDescriptor("board", "probe"), a.provider());
    _ = try registry.add(testDescriptor("other", "other"), b.provider());
    var scratch: [32768]u8 = undefined;
    var context: served.Context = .{ .session = undefined, .scratch = &scratch, .targets = &registry };
    var other: served.Context = .{ .session = undefined, .scratch = &scratch, .targets = &registry };
    var buffers: [5][70000]u8 = undefined;
    var loop = served.rpc_lib.Loopback.init(&buffers[0], &buffers[1]);
    var client = proto.Client.init(loop.a(), &buffers[2], proto.capabilities | wire.capability);
    var server = served.Server.init(loop.b(), &buffers[3], &context, proto.capabilities | wire.capability);
    const tx = &buffers[4];
    try client.greet(tx);
    try std.testing.expectEqual(served.rpc_lib.Step.greeted, try server.poll(tx));
    _ = (try client.poll(tx)).?;
    _ = try client.call(struct {}, @backingInt(wire.Method.list), .{}, 0, tx);
    try std.testing.expectEqual(served.rpc_lib.Step.answered, try server.poll(tx));
    const listing = try proto.decode(wire.Text, (try client.poll(tx)).?.response.result.ok);
    try std.testing.expect(std.mem.indexOf(u8, listing.json, "board") != null);
    const selected: wire.Selection = .{
        .host_id = "fixture-host",
        .probe_id = "probe",
        .board_id = "board",
        .generation = gen,
        .disambiguation = "",
    };
    _ = try client.call(wire.Selection, @backingInt(wire.Method.reserve), selected, 0, tx);
    try std.testing.expectEqual(served.rpc_lib.Step.answered, try server.poll(tx));
    _ = (try client.poll(tx)).?.response.result.ok;
    try std.testing.expectEqual(wire.codes.busy, @backingInt(@This().reserve(&other, selected).err));
    const owned_err = @This().perform(&other, wire.operation(selected, .halt)).err;
    try std.testing.expectEqual(wire.codes.ownership, @backingInt(owned_err));
    _ = try client.call(wire.Perform, @backingInt(wire.Method.perform), wire.operation(selected, .halt), 0, tx);
    try std.testing.expectEqual(served.rpc_lib.Step.answered, try server.poll(tx));
    const performed = try proto.decode(wire.Text, (try client.poll(tx)).?.response.result.ok);
    try std.testing.expectEqualStrings("{\"ok\":true}", performed.json);
    try std.testing.expectEqual(@as(usize, 1), a.calls);
    try std.testing.expectEqual(@as(usize, 0), b.calls);
    served.forget(&context);
    try std.testing.expectEqual(@as(u8, 1), @This().reserve(&other, selected).ok.accepted);
    served.forget(&other);
    try std.testing.expect(registry.entries[0].?.owner == null);
}

test "a full inventory lists bounded metadata even when JSON escaping expands it" {
    const gpa = std.testing.allocator;
    var registry: ra8_host.targets.Registry = .{};
    var log: TestTargetLog = .{};
    var boards: [32][32]u8 = undefined;
    var probes: [32][32]u8 = undefined;
    const metadata: [128]u8 = @splat(0);
    for (&boards, &probes, 0..) |*board, *probe, index| {
        var target = testDescriptor(
            try std.fmt.bufPrint(board, "board-{d}", .{index}),
            try std.fmt.bufPrint(probe, "probe-{d}", .{index}),
        );
        target.probe_serial = &metadata;
        target.board_serial = &metadata;
        target.vendor = &metadata;
        target.model = &metadata;
        target.cores = &metadata;
        target.disambiguation = &metadata;
        _ = try registry.add(target, log.provider());
    }
    const scratch = try gpa.alloc(u8, wire.max_json);
    defer gpa.free(scratch);
    var context: served.Context = .{ .session = undefined, .scratch = scratch, .targets = &registry };
    const result = @This().list(&context, .{});
    try std.testing.expect(result == .ok);
    try std.testing.expect(result.ok.json.len > 32768);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, result.ok.json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 32), parsed.value.array.items.len);
}

const RpcFlashProvider = struct {
    flashed: usize = 0,
    resets: usize = 0,
    fn perform(ctx: *anyopaque, action: ra8_host.targets.Action, _: []u8) ![]const u8 {
        const self: *RpcFlashProvider = @ptrCast(@alignCast(ctx));
        if (action == .reset) {
            self.resets += 1;
            return "{\"reset\":true}";
        }
        return "{\"ok\":true}";
    }
    fn flash(ctx: *anyopaque, elf: []const u8, out: []u8) ![]const u8 {
        const self: *RpcFlashProvider = @ptrCast(@alignCast(ctx));
        self.flashed += 1;
        return std.fmt.bufPrint(out, "{{\"flashed\":true,\"bytes\":{d}}}", .{elf.len});
    }
};

test "target RPC streams chunked ELF flash reset and emits progress events on topic 0x183" {
    const gpa = std.testing.allocator;
    var registry: ra8_host.targets.Registry = .{};
    var prov: RpcFlashProvider = .{};
    var desc = testDescriptor("fpb-ra8e1", "jlink-a");
    desc.operations = &.{ .registers, .flash, .reset };
    desc.capabilities = .{ .hardware_debug = true, .flash = true };
    const gen = try registry.add(desc, .{
        .context = &prov,
        .performFn = RpcFlashProvider.perform,
        .flashFn = RpcFlashProvider.flash,
    });

    var scratch: [32768]u8 = undefined;
    var context: served.Context = .{
        .session = undefined,
        .scratch = &scratch,
        .targets = &registry,
        .gpa = gpa,
    };
    defer served.forget(&context);

    const sel: wire.Selection = .{
        .host_id = "fixture-host",
        .probe_id = "jlink-a",
        .board_id = "fpb-ra8e1",
        .generation = gen,
        .disambiguation = "",
    };
    try std.testing.expectEqual(@as(u8, 1), @This().reserve(&context, sel).ok.accepted);
    const image = "synthetic-elf-payload";
    try std.testing.expectEqual(@as(u8, 1), @This().flashBegin(&context, .{
        .total_len = image.len,
        .checksum = std.hash.Crc32.hash(image),
    }).ok.accepted);
    try std.testing.expectEqual(@as(u8, 1), @This().flashChunk(&context, .{
        .offset = 0,
        .bytes = image,
    }).ok.accepted);
    const committed = @This().flashCommit(&context, .{
        .host_id = sel.host_id,
        .probe_id = sel.probe_id,
        .board_id = sel.board_id,
        .generation = sel.generation,
        .disambiguation = sel.disambiguation,
        .reset = 1,
        .uart = 0,
    });
    try std.testing.expect(committed == .ok);
    try std.testing.expect(std.mem.indexOf(u8, committed.ok.json, "\"flashed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, committed.ok.json, "\"reset\":{\"reset\":true}") != null);
    try std.testing.expectEqual(@as(usize, 1), prov.flashed);
    try std.testing.expectEqual(@as(usize, 1), prov.resets);
    try std.testing.expectEqual(@as(usize, 2), context.target_flash.progress.count);
}
