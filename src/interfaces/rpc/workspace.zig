//! Thin workspace routes onto host workspace registry and file operations.
const std = @import("std");

const Ack = @import("session/rpc.zig").Ack;
const builds = @import("build.zig");
const Context = @import("session/handlers.zig").Context;
const host = @import("ra8_host").workspace;
const project = @import("project.zig");
const rpc = @import("ra8_rpc_wire");
const wire = @import("workspace_wire.zig");

pub const routes = .{
    .{ @backingInt(wire.Method.list), list },
    .{ @backingInt(wire.Method.stat), stat },
    .{ @backingInt(wire.Method.read), read },
    .{ @backingInt(wire.Method.write), write },
    .{ @backingInt(wire.Method.watch), watch },
    .{ @backingInt(wire.Method.unwatch), unwatch },
    .{ @backingInt(wire.Method.create), create },
    .{ @backingInt(wire.Method.open), open },
    .{ @backingInt(wire.Method.info), info },
    .{ @backingInt(wire.Method.list_workspaces), listWorkspaces },
    .{ @backingInt(wire.Method.detach), detach },
    .{ @backingInt(wire.Method.remove), remove },
};

pub fn list(context: *Context, args: wire.List) rpc.Outcome(wire.Page) {
    const root = context.workspace orelse return refuse(wire.Page, error.Unavailable);
    if (args.limit == 0 or args.limit > host.max_page_entries) return .{ .err = .bad_args };
    var entries: [host.max_page_entries]host.Entry = undefined;
    var names: [16_384]u8 = undefined;
    const page = root.list(
        args.path,
        args.offset,
        entries[0..args.limit],
        &names,
    ) catch |err| return refuse(
        wire.Page,
        err,
    );
    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, 65_536)]);
    std.json.Stringify.value(page.entries, .{}, &out) catch |err| return refuse(wire.Page, err);
    return .{
        .ok = .{
            .offset = args.offset,
            .count = @intCast(page.entries.len),
            .more = @intFromBool(page.more),
            .entries = out.buffered(),
        },
    };
}

pub fn stat(context: *Context, args: wire.Path) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    return .{ .ok = root.stat(args.path) catch |err| return refuse(wire.Version, err) };
}

pub fn read(context: *Context, args: wire.Read) rpc.Outcome(wire.Contents) {
    const root = context.workspace orelse return refuse(wire.Contents, error.Unavailable);
    if (context.scratch.len < wire.version_bytes or
        args.length > host.max_file_bytes or
        args.length > context.scratch.len - wire.version_bytes) return refuse(wire.Contents, error.TooLarge);
    const found = root.read(
        args.path,
        args.offset,
        context.scratch[wire.version_bytes..][0..args.length],
    ) catch |err| return refuse(wire.Contents, err);
    const version = wire.encodeVersion(
        found.version,
        context.scratch[0..wire.version_bytes],
    ) catch |err| return refuse(
        wire.Contents,
        err,
    );
    return .{ .ok = .{ .version = version, .eof = @intFromBool(found.eof), .bytes = found.bytes } };
}

pub fn write(context: *Context, args: wire.Write) rpc.Outcome(wire.Version) {
    const root = context.workspace orelse return refuse(wire.Version, error.Unavailable);
    const expected = wire.decodeVersion(args.expected) catch return .{ .err = .bad_args };
    return .{ .ok = root.write(args.path, args.bytes, expected) catch |err| return refuse(wire.Version, err) };
}

pub fn watch(context: *Context, args: wire.Path) rpc.Outcome(wire.Watch) {
    const root = context.workspace orelse return refuse(wire.Watch, error.Unavailable);
    var buffer: [host.path.capacity]u8 = undefined;
    const path = host.path.normalize(args.path, &buffer) catch |err| return refuse(wire.Watch, err);
    const version = root.observe(path) catch |err| return refuse(wire.Watch, err);
    return .{
        .ok = .{
            .id = context.workspace_watches.add(path, version) catch |err| return refuse(wire.Watch, err),
        },
    };
}

pub fn unwatch(context: *Context, args: wire.Watch) rpc.Outcome(Ack) {
    if (context.workspace == null) return refuse(Ack, error.Unavailable);
    context.workspace_watches.remove(args.id) catch |err| return refuse(Ack, err);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn create(context: *Context, args: wire.Create) rpc.Outcome(wire.Info) {
    const reg = context.workspace_registry orelse return refuse(wire.Info, error.Unavailable);
    const rec = reg.create(.{
        .id = args.id,
        .name = args.name,
        .root = args.root,
        .preset = args.preset,
        .artifact = args.artifact,
        .scaffold_dirs = true,
    }) catch |err| return refuse(wire.Info, err);
    syncContext(context, reg);
    return .{ .ok = infoFromRecord(rec) };
}

pub fn open(context: *Context, args: wire.Open) rpc.Outcome(wire.Info) {
    const reg = context.workspace_registry orelse return refuse(wire.Info, error.Unavailable);
    const rec = reg.open(.{
        .id = args.id,
        .root = args.root,
        .scaffold_dirs = true,
    }) catch |err| return refuse(wire.Info, err);
    syncContext(context, reg);
    return .{ .ok = infoFromRecord(rec) };
}

pub fn info(context: *Context, _: struct {}) rpc.Outcome(wire.Info) {
    if (context.workspace_registry) |reg| {
        if (reg.current()) |rec| return .{ .ok = infoFromRecord(rec) };
        return .{ .ok = emptyInfo() };
    }
    const ws = context.workspace orelse return refuse(wire.Info, error.Unavailable);
    const cap = @min(context.scratch.len, host.path.capacity);
    const len = ws.dir.realPath(ws.io, context.scratch[0..cap]) catch |err| return refuse(wire.Info, err);
    const root_path = context.scratch[0..len];
    return .{
        .ok = .{
            .attached = 1,
            .id = "",
            .name = host.store.displayNameFromPath(root_path),
            .root = root_path,
            .preset = "",
            .artifact = "",
            .created_ns = 0,
            .updated_ns = 0,
        },
    };
}

pub fn listWorkspaces(context: *Context, _: struct {}) rpc.Outcome(wire.RegistryPage) {
    const reg = context.workspace_registry orelse return refuse(wire.RegistryPage, error.Unavailable);
    const records = reg.recordsSlice();
    var out: std.Io.Writer = .fixed(context.scratch[0..@min(context.scratch.len, 65_536)]);
    host.store.writeRecordsJson(records, &out) catch |err| return refuse(wire.RegistryPage, err);
    return .{
        .ok = .{
            .count = @intCast(@min(records.len, host.store.max_workspaces)),
            .active_id = reg.activeId(),
            .entries = out.buffered(),
        },
    };
}

pub fn detach(context: *Context, _: struct {}) rpc.Outcome(Ack) {
    const reg = context.workspace_registry orelse return refuse(Ack, error.Unavailable);
    reg.detach() catch |err| return refuse(Ack, err);
    syncContext(context, reg);
    return .{ .ok = .{ .accepted = 1 } };
}

pub fn remove(context: *Context, args: wire.Id) rpc.Outcome(Ack) {
    const reg = context.workspace_registry orelse return refuse(Ack, error.Unavailable);
    reg.remove(args.id) catch |err| return refuse(Ack, err);
    syncContext(context, reg);
    return .{ .ok = .{ .accepted = 1 } };
}

fn syncContext(context: *Context, reg: *host.Registry) void {
    project.forget(context);
    builds.forget(context);
    context.workspace_watches.clear();
    const active = reg.activeWorkspace();
    context.workspace = active;
    context.project_base_workspace = active;
    if (context.project) |proj| {
        if (active) |ws| proj.base = ws;
    }
}

fn infoFromRecord(rec: host.Record) wire.Info {
    return .{
        .attached = 1,
        .id = rec.id,
        .name = rec.name,
        .root = rec.root,
        .preset = rec.preset,
        .artifact = rec.artifact,
        .created_ns = rec.created_ns,
        .updated_ns = rec.updated_ns,
    };
}

fn emptyInfo() wire.Info {
    return .{
        .attached = 0,
        .id = "",
        .name = "",
        .root = "",
        .preset = "",
        .artifact = "",
        .created_ns = 0,
        .updated_ns = 0,
    };
}

fn refuse(comptime T: type, err: anyerror) rpc.Outcome(T) {
    const code: u16 = switch (err) {
        error.Unavailable => wire.codes.unavailable,
        error.InvalidPath, error.SymLinkLoop, error.NotDir, error.NoHome => wire.codes.invalid_path,
        error.Conflict, error.WouldBlock => wire.codes.conflict,
        error.TooLarge,
        error.NoSpaceLeft,
        error.WriteFailed,
        error.NameTooLong,
        error.TooManyWatches,
        error.TooManyEntries,
        error.TooManyWorkspaces,
        => wire.codes.too_large,
        error.FileNotFound => wire.codes.not_found,
        error.InvalidWatch => wire.codes.invalid_watch,
        error.NotFile => wire.codes.not_file,
        error.BadPage, error.BadOffset, error.InvalidName, error.InvalidId => return .{ .err = .bad_args },
        else => wire.codes.io,
    };
    return .{ .err = @fromBackingInt(code) };
}
