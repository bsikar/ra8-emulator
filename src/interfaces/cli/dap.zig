//! `ra8_emulator dap [--part NAME] [--cpu1 ELF] PORT [IMAGE]`: DAP server on loopback TCP.
//! Launch supplies `program`; attach uses the optional preloaded IMAGE and accepts reconnects.
const std = @import("std");

const cli_diag = @import("cli_diag.zig");
const dap = @import("ra8_dap");
const image_file = @import("image_file.zig");
const machine_mod = @import("ra8_chip").core.machine;
const ready = @import("ra8_host").sock.ready;
const session = @import("ra8_session");

pub const usage =
    "usage: ra8_emulator dap [--persist] [--part NAME] [--cpu1 CPU1.elf] PORT [IMAGE]\n" ++
    "  --part NAME       target machine (default ra8d2; alias --device)\n" ++
    "  --cpu1 CPU1.elf   optional companion CPU1 ELF image\n" ++
    "  --persist         keep listening for reconnects after disconnect\n" ++
    "  -h, --help        show this help message and exit\n";

pub const Owner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8d2,
    cpu1_path: ?[]const u8 = null,
    harness: ?session.harness.Harness = null,
    cpu1: session.cpu1.bringup.Cpu1 = .{},

    pub fn deinit(self: *Owner) void {
        self.cpu1.close(self.allocator);
        if (self.harness) |*h| h.deinit();
        self.harness = null;
    }

    pub fn open(context: *anyopaque, path: []const u8) anyerror!dap.adapter.Target {
        const self: *Owner = @ptrCast(@alignCast(context));
        if (self.harness != null) return error.TargetAlreadyLoaded;
        const bytes = try image_file.read(self.io, self.allocator, path);
        defer self.allocator.free(bytes);
        self.harness = try session.harness.open(self.allocator, self.io, .{
            .elf_bytes = bytes,
            .machine = self.machine,
            .history_frames = 0,
        });
        const h = &self.harness.?;
        h.session().history = null;
        if (self.cpu1_path) |c1_path| {
            const c1_bytes = try image_file.read(self.io, self.allocator, c1_path);
            defer self.allocator.free(c1_bytes);
            try self.cpu1.openBytes(self.allocator, h, c1_bytes);
        }
        return .{ .session = h.session(), .images = .{ h.image(), self.cpu1.image } };
    }
};

/// What `ra8_emulator dap [--part NAME] [--cpu1 CPU1.elf] PORT [IMAGE]` asked for.
pub const Args = struct {
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8d2,
    cpu1: ?[]const u8 = null,
    persist: bool = false,
    port: u16,
    image: ?[]const u8 = null,
};

/// The request `argv` makes, or null for a malformed line. `--part`, `--device`,
/// and `--cpu1` are taken only after the subcommand and only with a value.
const ParseState = struct {
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8d2,
    cpu1: ?[]const u8 = null,
    persist: bool = false,
    rest: [4][]const u8 = undefined,
    len: usize = 0,
};

pub fn parseArgs(argv: []const []const u8, machines: []const *const machine_mod.Machine) ?Args {
    var st: ParseState = .{};
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        if (!stepDapArg(&st, argv, &i, machines)) return null;
    }
    if (st.len < 3 or (st.cpu1 != null and !st.machine.hasSecond())) return null;
    const port = std.fmt.parseInt(u16, st.rest[2], 10) catch return null;
    return .{
        .machine = st.machine,
        .cpu1 = st.cpu1,
        .persist = st.persist,
        .port = port,
        .image = if (st.len == 4) st.rest[3] else null,
    };
}

fn stepDapArg(
    st: *ParseState,
    argv: []const []const u8,
    i: *usize,
    machines: []const *const machine_mod.Machine,
) bool {
    if (i.* >= 2 and isPartFlag(argv[i.*])) {
        i.* += 1;
        if (i.* >= argv.len) return false;
        st.machine = machine_mod.catalog.findIn(machines, argv[i.*]) orelse return false;
        return true;
    }
    if (i.* >= 2 and std.mem.eql(u8, argv[i.*], "--cpu1")) {
        i.* += 1;
        if (i.* >= argv.len or st.cpu1 != null) return false;
        st.cpu1 = argv[i.*];
        return true;
    }
    if (i.* >= 2 and std.mem.eql(u8, argv[i.*], "--persist")) {
        st.persist = true;
        return true;
    }
    if (st.len == st.rest.len) return false;
    st.rest[st.len] = argv[i.*];
    st.len += 1;
    return true;
}

fn isPartFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--part") or std.mem.eql(u8, arg, "--device");
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    if (argv.len >= 3 and cli_diag.hasHelpFlag(argv[2..])) {
        cli_diag.writeStdout(io, usage);
        return 0;
    }
    const args = parseArgs(argv, &machine_mod.catalog.all) orelse {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    var owner: Owner = .{ .allocator = allocator, .io = io, .machine = args.machine, .cpu1_path = args.cpu1 };
    defer owner.deinit();
    var adapter: dap.adapter.Adapter = .{
        .allocator = allocator,
        .opener = .{ .context = &owner, .openFn = Owner.open },
    };
    defer adapter.deinit();
    if (args.image) |path| {
        adapter.target = Owner.open(&owner, path) catch |err| {
            std.debug.print("dap: cannot open {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }
    listenMode(allocator, io, args.port, &adapter, args.persist, args.image != null) catch |err| {
        std.debug.print("dap: tcp:127.0.0.1:{d}: {s}\n", .{ args.port, @errorName(err) });
        return 1;
    };
    return 0;
}

pub fn listen(allocator: std.mem.Allocator, io: std.Io, port: u16, adapter: *dap.adapter.Adapter) !void {
    return listenMode(allocator, io, port, adapter, false, false);
}

pub fn listenMode(
    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    adapter: *dap.adapter.Adapter,
    persist: bool,
    attach_mode: bool,
) !void {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("dap: listening on tcp:{f}\n", .{server.socket.address});
    while (true) {
        const stream = try server.accept(io);
        defer stream.close(io);
        serve(allocator, io, stream, adapter) catch |err| {
            if (!persist) return err;
            std.log.warn("dap: client disconnected: {s}", .{@errorName(err)});
        };
        const stay = persist or (attach_mode and adapter.keep_alive);
        if (!stay) return;
        adapter.resetForReconnect();
    }
}

fn serve(allocator: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, adapter: *dap.adapter.Adapter) !void {
    var decoder: dap.framing.Decoder = .{};
    var reply: std.Io.Writer.Allocating = .init(allocator);
    defer reply.deinit();
    var bytes: [4096]u8 = undefined;
    while (!adapter.closed) {
        const available = try ready.wait(io, stream.socket.handle, if (adapter.pending != null) 0 else 20);
        if (available.any()) {
            if (!try readIntoAdapter(io, stream, &bytes, &decoder, adapter, &reply.writer)) return;
        }
        if (!adapter.closed) try adapter.pump(&reply.writer);
        if (reply.written().len != 0) {
            try ready.sendAll(io, stream.socket.handle, reply.written(), 2000);
            reply.clearRetainingCapacity();
        }
    }
}

fn readIntoAdapter(
    io: std.Io,
    stream: std.Io.net.Stream,
    bytes: []u8,
    decoder: *dap.framing.Decoder,
    adapter: *dap.adapter.Adapter,
    out: *std.Io.Writer,
) !bool {
    var buffers = [_][]u8{bytes};
    const got = try stream.readWithControl(io, &buffers, &.{});
    if (got.data_len == 0) return false;
    for (bytes[0..got.data_len]) |byte| {
        if (try decoder.push(byte)) |message| try adapter.request(message, out);
        if (adapter.closed) break;
    }
    return true;
}

test "dap defaults to ra8d2, parses --cpu1, handles --help with exit 0, usage with 2, missing ELF with 1" {
    const plain = parseArgs(&.{ "emu", "dap", "4711" }, &machine_mod.catalog.all).?;
    try std.testing.expectEqual(&machine_mod.catalog.ra8d2, plain.machine);
    const dual = parseArgs(&.{ "emu", "dap", "--cpu1", "c1.elf", "4711", "c0.elf" }, &machine_mod.catalog.all).?;
    try std.testing.expectEqualStrings("c1.elf", dual.cpu1.?);
    try std.testing.expectEqualStrings("c0.elf", dual.image.?);
    try std.testing.expect(cli_diag.hasHelpFlag(&.{"--help"}));
    try std.testing.expectEqual(@as(u8, 2), try run(std.testing.allocator, std.testing.io, &.{ "emu", "dap" }));
    try std.testing.expectEqual(
        @as(u8, 1),
        try run(std.testing.allocator, std.testing.io, &.{ "emu", "dap", "4711", "/nonexistent/ra8_missing.elf" }),
    );
}
