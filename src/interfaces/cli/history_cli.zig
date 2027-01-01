//! `ra8_emulator history`: the persistent history's command line
//! (RA8EMU-1196, slice 16 M2). The tools open an existing history root of
//! any role and read it; only `rm` and `prune` change it, and both act on
//! single sessions under their own locks, so nothing a live session holds
//! is ever touched. Findings and byte counts go to stdout; complaints go
//! to stderr.
const std = @import("std");

const cli_diag = @import("cli_diag.zig");
const history = @import("ra8_host").history;

const bind = struct {
    const rpc = @import("ra8_rpc");

    const prune_referrer = rpc.history_bind.prune_referrer;
    const pack_store = rpc.pack_store;
    const history_live = rpc.history_live;
};
const history_branch_cli = @import("history_branch_cli.zig");
const history_maint_cli = @import("history_maint_cli.zig");
const history_replay_elf_cli = @import("history_replay_elf_cli.zig");

pub const usage =
    \\usage: ra8_emulator history --root DIR ls
    \\       ra8_emulator history --root DIR du [SESSION]
    \\       ra8_emulator history --root DIR rm [--kept] SESSION
    \\       ra8_emulator history --root DIR prune
    \\       ra8_emulator history --root DIR thin [--gap ROUNDS] SESSION
    \\       ra8_emulator history --root DIR reroot --confirm SESSION CHECKPOINT_ID
    \\       ra8_emulator history --root DIR branch ls [SESSION]
    \\       ra8_emulator history --root DIR branch rm [--confirm] SESSION BRANCH_ID
    \\       ra8_emulator history --root DIR replay-elf SESSION --elf PATH [--json]
    \\       ls lists the root's entries with their state; du reports bytes,
    \\       all sessions or one; rm removes a session, --kept for a kept
    \\       one; prune sweeps each closed session's orphaned objects and
    \\       leftover frame cache, and never opens a session whose lock
    \\       another host still holds; branch ls lists branches of a session
    \\       or all sessions; branch rm removes a branch with --confirm;
    \\       thin drops checkpoints so none are more than ROUNDS apart
    \\       (default 4096) and reroot drops the history before a checkpoint;
    \\       both then reclaim the dropped objects and compact the packs;
    \\       replay-elf runs the session's root-line (branch 0) recorded inputs
    \\       against the rebuilt CPU0 ELF at PATH without writing the history,
    \\       and exits 0 when every root-line checkpoint matches (at least one)
    \\       and 3 at the first that does not (including post-load writes to
    \\       read-only or load-copy memory). CPU1 runs offline from its recorded
    \\       root bytes; CPU1 override and non-root branch replay are unsupported.
    \\       Exit 1
    \\       reports invalid build/model/snapshot identity, unsupported root
    \\       configuration or no root checkpoints; only CPU0 ELF identity is overridden.
    \\
;

pub const BranchSub = union(enum) {
    ls: ?[]const u8,
    rm: struct { session: []const u8, branch_id: u32, confirm: bool },
};

pub const Op = enum { ls, du, rm, prune, branch, thin, reroot, @"replay-elf" };

const Command = struct {
    op: Op,
    root: []const u8,
    entry: ?[]const u8 = null,
    kept: bool = false,
    branch_sub: ?BranchSub = null,
    confirm: bool = false,
    gap: u64 = 4096,
    checkpoint: u32 = 0,
    elf: ?[]const u8 = null,
    json: bool = false,
};

/// The flags come in any order; words name the operation and its target.
const ParsedArgs = struct {
    root: []const u8 = "",
    kept: bool = false,
    confirm: bool = false,
    gap: ?u64 = null,
    elf: ?[]const u8 = null,
    json: bool = false,
    words_buf: [8][]const u8 = undefined,
    words_len: usize = 0,
};

fn nextFlagArg(argv: []const []const u8, i: *usize, already_set: bool) ![]const u8 {
    i.* += 1;
    if (i.* >= argv.len or already_set) return error.Usage;
    return argv[i.*];
}

fn parseFlagToken(p: *ParsedArgs, argv: []const []const u8, i: *usize) !bool {
    const arg = argv[i.*];
    if (std.mem.eql(u8, arg, "--root")) {
        p.root = try nextFlagArg(argv, i, p.root.len != 0);
        return true;
    }
    if (std.mem.eql(u8, arg, "--gap")) {
        const raw = try nextFlagArg(argv, i, p.gap != null);
        const val = std.fmt.parseInt(u64, raw, 10) catch return error.Usage;
        if (val == 0) return error.Usage;
        p.gap = val;
        return true;
    }
    if (std.mem.eql(u8, arg, "--elf")) {
        p.elf = try nextFlagArg(argv, i, p.elf != null);
        return true;
    }
    return parseBoolFlag(p, arg);
}

fn parseBoolFlag(p: *ParsedArgs, arg: []const u8) !bool {
    if (std.mem.eql(u8, arg, "--kept")) {
        try once(&p.kept);
        return true;
    }
    if (std.mem.eql(u8, arg, "--json")) {
        try once(&p.json);
        return true;
    }
    if (std.mem.eql(u8, arg, "--confirm")) {
        try once(&p.confirm);
        return true;
    }
    return false;
}

fn finishCommand(op: Op, p: *const ParsedArgs, words: []const []const u8) !Command {
    var command = Command{ .op = op, .root = p.root, .kept = p.kept };
    switch (op) {
        .ls, .prune => if (p.kept or p.confirm or words.len > 1) return error.Usage,
        .du => {
            if (p.kept or p.confirm or words.len > 2) return error.Usage;
            if (words.len == 2) command.entry = words[1];
        },
        .rm => {
            if (p.confirm or words.len != 2) return error.Usage;
            command.entry = words[1];
        },
        .thin => {
            if (p.kept or p.confirm or words.len != 2) return error.Usage;
            command.entry = words[1];
            command.gap = p.gap orelse command.gap;
        },
        else => try finishExtendedOp(&command, op, p, words),
    }
    return command;
}

fn finishExtendedOp(command: *Command, op: Op, p: *const ParsedArgs, words: []const []const u8) !void {
    if (p.kept or p.gap != null) return error.Usage;
    switch (op) {
        .reroot => {
            if (words.len != 3) return error.Usage;
            command.entry = words[1];
            command.checkpoint = std.fmt.parseInt(u32, words[2], 10) catch return error.Usage;
            command.confirm = p.confirm;
        },
        .@"replay-elf" => {
            if (p.confirm or words.len != 2) return error.Usage;
            command.entry = words[1];
            command.elf = p.elf orelse return error.Usage;
            command.json = p.json;
        },
        .branch => {
            if (words.len < 2) return error.Usage;
            command.branch_sub = try branchSub(words, p.confirm);
        },
        else => unreachable,
    }
}

pub fn parse(argv: []const []const u8) !Command {
    if (argv.len < 3) return error.Usage;
    var parsed: ParsedArgs = .{};
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (try parseFlagToken(&parsed, argv, &i)) continue;
        if (parsed.words_len >= parsed.words_buf.len) return error.Usage;
        parsed.words_buf[parsed.words_len] = argv[i];
        parsed.words_len += 1;
    }
    if (parsed.root.len == 0 or parsed.words_len == 0) return error.Usage;
    const words = parsed.words_buf[0..parsed.words_len];
    const op = std.meta.stringToEnum(Op, words[0]) orelse return error.Usage;
    if ((parsed.elf != null or parsed.json) and op != .@"replay-elf") return error.Usage;
    return finishCommand(op, &parsed, words);
}

/// A flag that may be given once.
fn once(seen: *bool) !void {
    if (seen.*) return error.Usage;
    seen.* = true;
}

fn branchSub(words: []const []const u8, confirm: bool) !BranchSub {
    if (std.mem.eql(u8, words[1], "ls")) {
        if (words.len > 3 or confirm) return error.Usage;
        return .{ .ls = if (words.len == 3) words[2] else null };
    }
    if (!std.mem.eql(u8, words[1], "rm") or words.len != 4) return error.Usage;
    const b_id = std.fmt.parseInt(u32, words[3], 0) catch return error.Usage;
    return .{ .rm = .{ .session = words[2], .branch_id = b_id, .confirm = confirm } };
}

/// The root the flags name, in the role its own marker claims. The tools
/// try every role rather than one, so a single command line serves cache
/// and kept roots alike; a directory with no marker is refused, never
/// adopted.
fn openRoot(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !history.base.Base {
    const absolute = try absolutePath(allocator, io, path);
    defer allocator.free(absolute);
    inline for (.{ .cache, .kept, .runtime }) |role| {
        if (history.base.Base.existing(allocator, io, absolute, role)) |found| {
            return found;
        } else |err| switch (err) {
            error.WrongRole => {},
            else => return err,
        }
    }
    return error.Unmarked;
}

/// A root path the command line took may be relative; the history root
/// itself must be absolute, so resolve here and once.
fn absolutePath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPath(io, &buffer);
    return std.fs.path.join(allocator, &.{ buffer[0..len], path });
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    if (argv.len >= 3 and cli_diag.hasHelpFlag(argv[2..])) {
        cli_diag.writeStdout(io, usage);
        return 0;
    }
    const command = parse(argv) catch {
        std.Io.File.stderr().writeStreamingAll(io, usage) catch |err| {
            std.log.err("history: failed to write usage: {s}", .{@errorName(err)});
        };
        return 2;
    };
    var base = openRoot(allocator, io, command.root) catch |err| {
        std.debug.print("history: cannot open root '{s}': {s}\n", .{ command.root, @errorName(err) });
        return 1;
    };
    defer base.close();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const outcome = switch (command.op) {
        .ls => listRoot(&base, &stdout.interface),
        .du => reportBytes(&base, &stdout.interface, command.entry),
        .rm => removeOne(&base, &stdout.interface, command.entry.?, command.kept),
        .prune => sweepClosed(allocator, &base, &stdout.interface),
        .thin => history_maint_cli.thin(allocator, &base, command.entry.?, false, command.gap, &stdout.interface),
        .reroot => history_maint_cli.reroot(
            allocator,
            &base,
            command.entry.?,
            false,
            command.checkpoint,
            command.confirm,
            &stdout.interface,
        ),
        .@"replay-elf" => history_replay_elf_cli.run(
            allocator,
            io,
            &base,
            command.entry.?,
            command.elf.?,
            command.json,
            &stdout.interface,
        ),
        .branch => switch (command.branch_sub.?) {
            .ls => |session_name| history_branch_cli.listBranches(allocator, &base, session_name, &stdout.interface),
            .rm => |b_rm| history_branch_cli.removeBranch(
                allocator,
                &base,
                b_rm.session,
                b_rm.branch_id,
                b_rm.confirm,
                &stdout.interface,
            ),
        },
    };
    try stdout.interface.flush();
    return outcome catch |err| {
        std.debug.print("history: {s}\n", .{@errorName(err)});
        return 1;
    };
}

/// One line per entry the root holds: name, kind, and the state the
/// catalog read out of it, with kept flags and pointer targets after.
fn listRoot(base: *const history.base.Base, out: *std.Io.Writer) !u8 {
    var entries = try history.catalog.Iterator.init(base);
    while (try entries.next()) |entry| {
        try out.print("{s} {s} {s}", .{ entry.name, @tagName(entry.kind), @tagName(entry.status) });
        if (entry.kept) try out.writeAll(" kept");
        if (entry.pointer) |target| try out.print(" -> {s}", .{target});
        try out.writeAll("\n");
    }
    return 0;
}

/// The bytes an entry holds, or every session's bytes plus the total when
/// no session was named.
fn reportBytes(base: *const history.base.Base, out: *std.Io.Writer, entry: ?[]const u8) !u8 {
    if (entry) |name| {
        try out.print("{s} {d}\n", .{ name, try history.catalog.du(base, name) });
        return 0;
    }
    var total: u64 = 0;
    var entries = try history.catalog.Iterator.init(base);
    while (try entries.next()) |item| {
        if (item.kind != .session) continue;
        const bytes = try history.catalog.du(base, item.name);
        total += bytes;
        try out.print("{s} {d}\n", .{ item.name, bytes });
    }
    try out.print("total {d}\n", .{total});
    return 0;
}

/// Explicit rm: never a live or foreign session, and a kept one only when
/// `--kept` said so. The lifecycle module enforces both.
fn removeOne(base: *const history.base.Base, out: *std.Io.Writer, entry: []const u8, kept: bool) !u8 {
    try history.remove.entryRemove(base, entry, .{ .allow_kept = kept });
    try out.print("removed {s}\n", .{entry});
    return 0;
}

/// The quiescent prune: every closed session the root holds, swept one at
/// a time under its own session lock. A session whose sweep fails is
/// reported and the rest go on; the exit says the run was not clean.
fn sweepClosed(allocator: std.mem.Allocator, base: *const history.base.Base, out: *std.Io.Writer) !u8 {
    var failed = false;
    var entries = try history.catalog.Iterator.init(base);
    while (try entries.next()) |entry| {
        const closed = entry.status == .stale or entry.status == .kept;
        if (entry.kind != .session or !closed) continue;
        sweepSession(allocator, base, entry.name, entry.kept, out) catch |err| {
            failed = true;
            try out.print("{s}: {s}\n", .{ entry.name, @errorName(err) });
        };
    }
    return if (failed) 1 else 0;
}

/// One session's sweep: the session lock held, renames settled, the
/// orphan sweep walking the committed log through the RPC bind's
/// referrer, then the frame cache. The session is never closed, so an
/// ephemeral one stays exactly where it is; the lock file and the open
/// directory are all this touch leaves behind.
fn sweepSession(
    allocator: std.mem.Allocator,
    base: *const history.base.Base,
    name: []const u8,
    kept: bool,
    out: *std.Io.Writer,
) !void {
    var dir = try base.dir.openDir(base.io, name, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(base.io);
    var id: history.name.Id = undefined;
    @memcpy(&id, history.name.classify(name).id);
    const held = (try history.lock.take(base.io, base.dir, &id)) orelse return;
    defer held.close(base.io);
    try history.rename.settle(base.io, dir);
    // The storage adapter reads only the session's base, id, dir and
    // lock, so a closed session's sweep goes through the same Store the
    // live recorder uses, with no second adapter to keep honest.
    var session = history.session.Session{ .base = base, .id = id, .dir = dir, .lock = held, .kept = kept };
    const store = history.storage.Store.from(&session);
    const res = try history.prune.relief(store, allocator, bind.prune_referrer);
    try out.print(
        "{s}: {d} orphan objects ({d} bytes), {d} frames ({d} bytes)\n",
        .{ name, res.orphans, res.orphan_bytes, res.frames, res.frame_bytes },
    );
    // The pack step: packs more than 30% dead are rewritten.
    const packs = try bind.pack_store.PackStore.open(allocator, &session);
    defer packs.close();
    const compacted = try bind.history_live.compactPacks(store, allocator, packs, bind.prune_referrer.collect);
    try out.print(
        "{s}: {d} packs compacted ({d} -> {d} bytes)\n",
        .{ name, compacted.packs_removed, compacted.bytes_before, compacted.bytes_after },
    );
}

test "the history command line parses its four tools" {
    const listed = try parse(&.{ "ra8_emulator", "history", "ls", "--root", "/tmp/h" });
    try std.testing.expectEqual(Op.ls, listed.op);
    try std.testing.expectEqualStrings("/tmp/h", listed.root);
    try std.testing.expectEqual(@as(?[]const u8, null), listed.entry);

    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "du" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "nope", "--root", "/h" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "rm", "--root", "/h" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "ls", "--root", "/h", "extra" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "ls", "--kept", "--root", "/h" }));
    try std.testing.expectError(error.Usage, parse(&.{ "ra8_emulator", "history", "ls", "--root" }));
    try std.testing.expectError(error.Usage, parse(&.{
        "ra8_emulator",
        "history",
        "ls",
        "--root",
        "/a",
        "--root",
        "/b",
    }));

    const dropped = try parse(&.{
        "ra8_emulator",
        "history",
        "rm",
        "--root",
        "/h",
        "--kept",
        "deadbeef0102030405060708090a0b0c",
    });
    try std.testing.expectEqual(Op.rm, dropped.op);
    try std.testing.expect(dropped.kept);
    try std.testing.expectEqualStrings("deadbeef0102030405060708090a0b0c", dropped.entry.?);

    const counted = try parse(&.{
        "ra8_emulator",
        "history",
        "du",
        "--root",
        "/h",
        "deadbeef0102030405060708090a0b0c",
    });
    try std.testing.expectEqualStrings("deadbeef0102030405060708090a0b0c", counted.entry.?);
}

test "the history command line lists, measures and removes a root's sessions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var base = try history.base.Base.open(allocator, io, root, .cache);
    defer base.close();
    var session = try history.session.Session.create(&base, .{});
    defer session.dir.close(io);
    defer session.lock.close(io);

    var listed: [4096]u8 = undefined;
    var list_stream: std.Io.Writer = .fixed(&listed);
    try std.testing.expectEqual(@as(u8, 0), try listRoot(&base, &list_stream));
    const shown = listed[0..list_stream.end];
    try std.testing.expect(std.mem.indexOf(u8, shown, "live") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "kept") == null);

    var entries = try history.catalog.Iterator.init(&base);
    const entry = (try entries.next()).?;
    try std.testing.expectEqual(history.catalog.Status.live, entry.status);
    try std.testing.expectEqual(history.name.Kind.session, entry.kind);

    var counted: [4096]u8 = undefined;
    var du_stream: std.Io.Writer = .fixed(&counted);
    try std.testing.expectEqual(@as(u8, 0), try reportBytes(&base, &du_stream, entry.name));
    try std.testing.expect(std.mem.indexOf(u8, counted[0..du_stream.end], entry.name) != null);
    var counted_all: [4096]u8 = undefined;
    var du_all_stream: std.Io.Writer = .fixed(&counted_all);
    try std.testing.expectEqual(@as(u8, 0), try reportBytes(&base, &du_all_stream, null));
    try std.testing.expect(std.mem.indexOf(u8, counted_all[0..du_all_stream.end], "total ") != null);
}

test "the history command line sweeps a closed session's orphans and removes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var base = try history.base.Base.open(allocator, io, root, .cache);
    defer base.close();
    var session = try history.session.Session.create(&base, .{});
    const id = session.id;
    var objects = try history.paths.area(&session, .objects);
    var file = try objects.createFile(io, "deadbeef0102030405060708090a0b0c", .{ .read = true });
    try file.writeStreamingAll(io, "orphan bytes");
    file.close(io);
    objects.close(io);
    // An abandoned session: the owner record and every byte stay, the
    // lock goes, so the catalog reports it stale and the sweep may take it.
    session.dir.close(io);
    session.lock.close(io);

    var swept: [4096]u8 = undefined;
    var sweep_stream: std.Io.Writer = .fixed(&swept);
    try std.testing.expectEqual(@as(u8, 0), try sweepClosed(allocator, &base, &sweep_stream));
    try std.testing.expect(std.mem.indexOf(u8, swept[0..sweep_stream.end], "1 orphan objects") != null);

    var dropped: [4096]u8 = undefined;
    var rm_stream: std.Io.Writer = .fixed(&dropped);
    const name = try std.fmt.allocPrint(allocator, "{s}", .{&id});
    defer allocator.free(name);
    try std.testing.expectEqual(@as(u8, 0), try removeOne(&base, &rm_stream, name, false));
    try std.testing.expectError(error.NotFound, base.owns(name));
}

test "history --help exits 0 and missing root returns exit 1 without error trace (RA8EMU-1724, RA8EMU-1726)" {
    try std.testing.expect(cli_diag.hasHelpFlag(&.{"--help"}));
    try std.testing.expectEqual(
        @as(u8, 1),
        try run(std.testing.allocator, std.testing.io, &.{ "emu", "history", "--root", "/nonexistent/ra8_hist", "ls" }),
    );
}
