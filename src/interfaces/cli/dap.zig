//! `ra8_emulator dap [--part NAME] [--history N] [--cpu1 IMAGE] [--board-profile PATH] PORT [IMAGE]`:
//! one DAP client on loopback TCP. Launch supplies `program`; attach uses the optional preloaded IMAGE.
const std = @import("std");

const dap = @import("ra8_dap");
const file_ops = @import("ra8_session").file_ops;
const image_file = @import("image_file.zig");
const machine_mod = @import("ra8_chip").core.machine;
const ready = @import("ra8_host").sock.ready;
const session = @import("ra8_session");
const session_files = @import("ra8_host").session_files;

const max_profile_bytes: usize = 1024 * 1024;

pub const Owner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8p1,
    history_frames: u32 = 0,
    cpu1_path: ?[]const u8 = null,
    board_profile_path: ?[]const u8 = null,
    board_profile_text: ?[]u8 = null,
    cpu1: session.cpu1.bringup.Cpu1 = .{},
    harness: ?session.harness.Harness = null,

    pub fn deinit(self: *Owner) void {
        if (self.cpu1.image != null) self.cpu1.close(self.allocator);
        if (self.harness) |*h| h.deinit();
        if (self.board_profile_text) |txt| self.allocator.free(txt);
    }

    pub fn open(context: *anyopaque, path: []const u8) anyerror!dap.adapter.Target {
        const self: *Owner = @ptrCast(@alignCast(context));
        if (self.harness != null) return error.TargetAlreadyLoaded;
        const bytes = try image_file.read(self.io, self.allocator, path);
        defer self.allocator.free(bytes);
        if (self.board_profile_path) |prof_path| {
            self.board_profile_text = try std.Io.Dir.cwd().readFileAlloc(
                self.io,
                prof_path,
                self.allocator,
                .limited(max_profile_bytes),
            );
        }
        self.harness = try session.harness.open(self.allocator, self.io, .{
            .elf_bytes = bytes,
            .machine = self.machine,
            .history_frames = self.history_frames,
            .board_profile = self.board_profile_text,
        });
        const h = &self.harness.?;
        if (self.history_frames == 0) h.session().history = null;
        if (self.cpu1_path) |c1_path| {
            try self.cpu1.open(self.allocator, self.io, session_files.reader(file_ops.Reader), h, c1_path);
        }
        return .{ .session = h.session(), .images = .{ h.image(), self.cpu1.image } };
    }
};

/// What `ra8_emulator dap [--part NAME] [--history N] [--cpu1 IMAGE] [--board-profile PATH] PORT [IMAGE]` asked for.
pub const Args = struct {
    machine: *const machine_mod.Machine = &machine_mod.catalog.ra8p1,
    port: u16,
    image: ?[]const u8 = null,
    history_frames: u32 = 0,
    cpu1: ?[]const u8 = null,
    board_profile: ?[]const u8 = null,
};

/// Parse `ra8_emulator dap ...` arguments, or return null on malformed input.
pub fn parseArgs(argv: []const []const u8, machines: []const *const machine_mod.Machine) ?Args {
    var parsed: Args = .{ .port = 0 };
    var rest: [4][]const u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        if (!stepArg(argv, &i, machines, &parsed, &rest, &len)) return null;
    }
    if (len < 3) return null;
    if (parsed.cpu1 != null and !parsed.machine.hasSecond()) return null;
    parsed.port = std.fmt.parseInt(u16, rest[2], 10) catch return null;
    parsed.image = if (len == 4) rest[3] else null;
    return parsed;
}

fn stepArg(
    argv: []const []const u8,
    i: *usize,
    machines: []const *const machine_mod.Machine,
    parsed: *Args,
    rest: *[4][]const u8,
    len: *usize,
) bool {
    if (i.* >= 2) {
        if (tryFlag(argv, i, machines, parsed)) |ok| return ok;
    }
    if (len.* == rest.len) return false;
    rest[len.*] = argv[i.*];
    len.* += 1;
    return true;
}

fn tryFlag(
    argv: []const []const u8,
    i: *usize,
    machines: []const *const machine_mod.Machine,
    out: *Args,
) ?bool {
    const arg = argv[i.*];
    if (isPartFlag(arg)) {
        i.* += 1;
        if (i.* >= argv.len) return false;
        out.machine = machine_mod.catalog.findIn(machines, argv[i.*]) orelse return false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--history")) {
        i.* += 1;
        if (i.* >= argv.len) return false;
        out.history_frames = std.fmt.parseInt(u32, argv[i.*], 10) catch return false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--cpu1")) {
        i.* += 1;
        if (i.* >= argv.len) return false;
        out.cpu1 = argv[i.*];
        return true;
    }
    if (std.mem.eql(u8, arg, "--board-profile")) {
        i.* += 1;
        if (i.* >= argv.len) return false;
        out.board_profile = argv[i.*];
        return true;
    }
    return null;
}

fn isPartFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--part") or std.mem.eql(u8, arg, "--device");
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    const args = parseArgs(argv, &machine_mod.catalog.all) orelse {
        std.debug.print(
            "usage: ra8_emulator dap [--part NAME] [--history N] [--cpu1 IMAGE] [--board-profile PATH] PORT [IMAGE]\n",
            .{},
        );
        return 1;
    };
    var owner: Owner = .{
        .allocator = allocator,
        .io = io,
        .machine = args.machine,
        .history_frames = args.history_frames,
        .cpu1_path = args.cpu1,
        .board_profile_path = args.board_profile,
    };
    defer owner.deinit();
    var adapter: dap.adapter.Adapter = .{
        .allocator = allocator,
        .opener = .{ .context = &owner, .openFn = Owner.open },
    };
    defer adapter.deinit();
    if (args.image) |path| adapter.target = try Owner.open(&owner, path);
    try listen(allocator, io, args.port, &adapter);
    return 0;
}

pub fn listen(allocator: std.mem.Allocator, io: std.Io, port: u16, adapter: *dap.adapter.Adapter) !void {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("dap: listening on tcp:{f}\n", .{server.socket.address});
    const stream = try server.accept(io);
    defer stream.close(io);
    try serve(allocator, io, stream, adapter);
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
