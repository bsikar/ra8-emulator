//! The debugger on the Zig core (RA8EMU-117): `--cpu zig` with
//! `--debug-script` or `--debug`. The public harness owns CPU0 and its board;
//! this front adds the requested debugger mode and optional CPU1.
const std = @import("std");

const board_speed = @import("ra8_session").board.speed;
const cpu1_bringup = @import("ra8_session").cpu1.bringup;
const debug_front = @import("../debug_front.zig");
const file_ops = @import("ra8_session").file_ops;
const harness = @import("ra8_session").harness;
const pacer = @import("ra8_session").run.pacer;
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const rsp_dispatch = @import("ra8_gdb").rsp.dispatch;
const rsp_poll = @import("ra8_gdb").rsp.poll;
const RunPolicy = @import("ra8_session").run.policy.RunPolicy;
const script = @import("ra8_session").script;
const session_api = @import("ra8_session").api;
const session_files = @import("ra8_host").session_files;
const sock_ready = @import("ra8_host").sock.ready;
const transport_mod = @import("ra8_session").transport;
const zig_script = @import("ra8_session").zig.script;

/// Why a request cannot run on the Zig core's debugger yet, or null when it can.
pub fn refusal(request: debug_front.Request) ?[]const u8 {
    if (request.cpu != .zig) return "the debugger runs on --cpu zig";
    return null;
}

/// Open `request.image` through the public harness and serve its debugger.
pub fn run(allocator: std.mem.Allocator, io: std.Io, request: debug_front.Request, out: anytype) !u8 {
    if (refusal(request)) |why| {
        std.debug.print("{s}\n", .{why});
        return 2;
    }
    var opened = harness.open(
        allocator,
        io,
        .{
            .elf_path = request.image,
            .device = request.machine.part,
            .machine = request.machine,
            .files = session_files.cwd(file_ops.Ops),
        },
    ) catch |err| {
        std.debug.print("cannot open {s}: {s}\n", .{ request.image, @errorName(err) });
        return 1;
    };
    defer opened.deinit();
    var target: zig_script.ZigScript = .{ .image = opened.image(), .session = opened.session() };
    var asked: RunPolicy = .{};
    asked.attach(opened.board());
    // The debug run owns its host clock; the pacer it starts anchors on it.
    var host_clock = pacer.HostClock.init(io);
    var speed: board_speed.BoardSpeed = .{
        .time = &opened.board().time,
        .paced = &asked.pacing,
        .clock = host_clock.clock(),
    };
    target.session.speed = speed.hook();
    var other: cpu1_bringup.Cpu1 = .{};
    const named = request.cpu1 orelse return serve(
        allocator,
        io,
        &target,
        opened.transport(),
        request.mode,
        request.esp32c6,
        out,
    );
    other.open(allocator, io, session_files.reader(file_ops.Reader), &opened, named) catch |err| {
        std.debug.print("cannot bring up the second core from {s}: {s}\n", .{ named, @errorName(err) });
        return 1;
    };
    defer other.close(allocator);
    target.other_image = other.image;
    return serve(allocator, io, &target, opened.transport(), request.mode, request.esp32c6, out);
}

/// gdb on the port, or the script or terminal.
fn serve(
    allocator: std.mem.Allocator,
    io: std.Io,
    target: *zig_script.ZigScript,
    plane: *transport_mod.Transport,
    mode: debug_front.Mode,
    esp32c6_path: ?[]const u8,
    out: anytype,
) !u8 {
    if (mode == .gdb) return listenWithC6(allocator, io, target.session, plane, mode.gdb, esp32c6_path);
    return drive(allocator, io, target, mode, out);
}

/// Play the script or talk to the terminal.
fn drive(
    allocator: std.mem.Allocator,
    io: std.Io,
    target: *zig_script.ZigScript,
    mode: debug_front.Mode,
    out: anytype,
) !u8 {
    switch (mode) {
        .script => |path| {
            const text = std.Io.Dir.cwd().readFileAlloc(
                io,
                path,
                allocator,
                .limited(debug_front.limits.max_file),
            ) catch |err| {
                std.debug.print("cannot read {s}: {s}\n", .{ path, @errorName(err) });
                return 1;
            };
            defer allocator.free(text);
            _ = try script.play(target, text, out, true);
        },
        .interactive => try debug_front.converse(io, target, out),
        .gdb => unreachable,
    }
    try target.session.flushItm(target.session.currentCore(), out, true);
    return 0;
}

/// Serve one accepted gdb stream from the Zig core with 1-byte reads so a
/// queued `0x03` interrupt stays visible to `rsp_poll.Socket` during `.cont`.
fn serveStream(
    io: std.Io,
    live: *session_api.Session,
    plane: *transport_mod.Transport,
    stream: std.Io.net.Stream,
) !rsp_dispatch.server.End {
    return serveStreamWithRv32(io, live, plane, null, stream);
}

fn serveStreamWithRv32(
    io: std.Io,
    live: *session_api.Session,
    plane: *transport_mod.Transport,
    rv32: ?rsp_dispatch.multi_arch.Rv32Target,
    stream: std.Io.net.Stream,
) !rsp_dispatch.server.End {
    var wall_clock = pacer.HostClock.init(io);
    var socket = rsp_poll.Socket{ .handle = stream.socket.handle, .io = io };
    try live.setRunBudget(live.currentCore(), rsp_poll.chunk);
    var target: rsp_dispatch.zig_run.Target = .{
        .session = live,
        .poll = socket.poll(),
        .transport = plane,
        .wall = wall_clock.wall(),
    };
    var ma: rsp_dispatch.multi_arch.MultiArch = .{};
    var stub = rsp_dispatch.Dispatch{ .zig = &target };
    if (rv32) |rv| {
        ma = .{
            .arm_has_cpu1 = live.machine_desc.hasSecond() and live.hasCore(.cpu1),
            .rv32_cpu = rv.cpu,
            .rv32_bus = rv.bus,
            .poll = socket.poll(),
        };
        stub.multi_arch = &ma;
    }
    var in: [1]u8 = undefined;
    var out: [rsp_dispatch.server.limits.framed]u8 = undefined;
    var reader = stream.reader(io, &in);
    var writer = stream.writer(io, &out);
    return rsp_dispatch.server.serve(stub, &reader.interface, &writer.interface);
}

const c6_sram_bytes: usize = 512 * 1024;
const c6_sram_base: u32 = 0x4080_0000;

fn listenWithC6(
    allocator: std.mem.Allocator,
    io: std.Io,
    live: *session_api.Session,
    plane: *transport_mod.Transport,
    port: u16,
    esp32c6_path: ?[]const u8,
) !u8 {
    var sram: ?[]u8 = null;
    defer if (sram) |buf| allocator.free(buf);
    var c6: ra8_chip.core.riscv.esp32c6.Esp32C6 = undefined;
    var rv_cpu: ra8_chip.core.riscv.cpu.Cpu = .{};
    var rv_target: ?rsp_dispatch.multi_arch.Rv32Target = null;
    if (esp32c6_path) |path| {
        const img = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(c6_sram_bytes)) catch |err| {
            std.debug.print("cannot read {s}: {s}\n", .{ path, @errorName(err) });
            return 1;
        };
        defer allocator.free(img);
        const buf = try allocator.alloc(u8, c6_sram_bytes);
        @memset(buf, 0);
        @memcpy(buf[0..img.len], img);
        sram = buf;
        c6 = ra8_chip.core.riscv.esp32c6.Esp32C6.init(buf);
        rv_cpu.reset(c6_sram_base);
        rv_target = .{ .cpu = &rv_cpu, .bus = c6.busView() };
    }
    return listen(io, live, plane, rv_target, port);
}

/// Wait for gdb on the loopback port and serve it from the Zig core.
fn listen(
    io: std.Io,
    live: *session_api.Session,
    plane: *transport_mod.Transport,
    rv32: ?rsp_dispatch.multi_arch.Rv32Target,
    port: u16,
) !u8 {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        std.debug.print("cannot listen on 127.0.0.1:{d}: {s}\n", .{ port, @errorName(err) });
        return 1;
    };
    defer server.deinit(io);
    std.debug.print("gdb: listening on 127.0.0.1:{d}\n", .{port});
    const stream = try server.accept(io);
    defer stream.close(io);
    const end = try serveStreamWithRv32(io, live, plane, rv32, stream);
    std.debug.print("gdb: {s}\n", .{@tagName(end)});
    return 0;
}

const elf = ra8_board.image.elf;
const memmap = ra8_chip.core.memmap;

/// The program tests/session/zig/script.zig uses: a vector table at
/// sram_base, reset at +0x18, a loop calling a helper at +0x8.
const program = struct {
    const base: u32 = memmap.sram_base;
    const bytes = [_]u8{
        0x00, 0x00, 0x01, 0x22, 0x19, 0x00, 0x00, 0x22, 0x02, 0x49, 0x0a, 0x68, 0x10,
        0x44, 0x08, 0x60, 0x70, 0x47, 0x00, 0xbf, 0x54, 0x00, 0x00, 0x22, 0x10, 0xb5,
        0x00, 0x24, 0x05, 0x2c, 0x04, 0xd0, 0x20, 0x46, 0xff, 0xf7, 0xf1, 0xff, 0x01,
        0x34, 0xf8, 0xe7, 0x01, 0x20, 0xff, 0xf7, 0xec, 0xff, 0xfb, 0xe7, 0x70, 0x47,
    };
};

/// An ELF32 ARM image with one executable load segment holding `program`.
fn build(buffer: []u8) []u8 {
    @memset(buffer, 0);
    const header_len = @sizeOf(elf.Header);
    const ph_len = @sizeOf(elf.ProgramHeader);
    const code_off = header_len + ph_len;
    const head: *align(1) elf.Header = std.mem.bytesAsValue(elf.Header, buffer[0..header_len]);
    head.magic = .{ 0x7F, 'E', 'L', 'F' };
    head.class = 1;
    head.data = 1;
    head.version = 1;
    head.e_type = 2;
    head.e_machine = elf.em_arm;
    head.e_version = 1;
    head.e_entry = program.base + 0x19;
    head.e_phoff = header_len;
    head.e_ehsize = header_len;
    head.e_phentsize = ph_len;
    head.e_phnum = 1;
    const ph: *align(1) elf.ProgramHeader = std.mem.bytesAsValue(elf.ProgramHeader, buffer[header_len..][0..ph_len]);
    ph.* = .{
        .p_type = elf.pt_load,
        .p_offset = code_off,
        .p_vaddr = program.base,
        .p_paddr = program.base,
        .p_filesz = program.bytes.len,
        .p_memsz = program.bytes.len,
        .p_flags = elf.pf_x | 4,
        .p_align = 4,
    };
    @memcpy(buffer[code_off..][0..program.bytes.len], &program.bytes);
    return buffer[0 .. code_off + program.bytes.len];
}

test "--cpu zig is taken anywhere on a debugger command line" {
    const after = try debug_front.wanted(&.{ "ra8_emulator", "fw.elf", "--cpu", "zig", "--debug-script", "s.gdb" }).?;
    try std.testing.expectEqual(.zig, after.cpu);
    try std.testing.expectEqualStrings("fw.elf", after.image);
    try std.testing.expectEqualStrings("s.gdb", after.mode.script);
    const before = try debug_front.wanted(&.{ "ra8_emulator", "--cpu", "zig", "fw.elf", "--debug" }).?;
    try std.testing.expectEqual(.zig, before.cpu);
    try std.testing.expectEqualStrings("fw.elf", before.image);
    const last = try debug_front.wanted(&.{ "ra8_emulator", "fw.elf", "--gdb", "3333", "--cpu", "zig" }).?;
    try std.testing.expectEqual(.zig, last.cpu);
    try std.testing.expectEqual(@as(u16, 3333), last.mode.gdb);
    const plain = try debug_front.wanted(&.{ "ra8_emulator", "fw.elf", "--debug" }).?;
    try std.testing.expectEqual(.zig, plain.cpu);
    try std.testing.expectError(error.BadUsage, debug_front.wanted(&.{
        "ra8_emulator",
        "fw.elf",
        "--debug",
        "--cpu",
        "other",
    }).?);
}

test "an unknown --cpu is bad usage for the debugger and left alone for a run" {
    try std.testing.expectError(error.BadUsage, debug_front.wanted(&.{
        "ra8_emulator",
        "fw.elf",
        "--cpu",
        "z80",
        "--debug",
    }).?);
    try std.testing.expectEqual(null, debug_front.wanted(&.{ "ra8_emulator", "fw.elf", "--cpu", "z80" }));
}

test "--gdb runs on the Zig core; what its debugger does not take yet says so" {
    try std.testing.expectEqual(null, refusal(.{ .mode = .interactive, .cpu = .zig }));
    try std.testing.expectEqual(null, refusal(.{ .mode = .{ .gdb = 1 }, .cpu = .zig }));
    try std.testing.expectEqual(null, refusal(.{ .mode = .interactive, .cpu = .zig, .cpu1 = "c.elf" }));
    try std.testing.expectEqual(null, refusal(.{ .mode = .{ .gdb = 1 }, .cpu = .zig, .cpu1 = "c.elf" }));
}

test "a --cpu zig --debug-script command line plays the script on the Zig core" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "s.gdb", .data = "break 0x22000008\nrun\nbt\nquit\n" });
    var buffer: [256]u8 = undefined;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fw.elf", .data = build(&buffer) });
    var script_buffer: [128]u8 = undefined;
    const script_path = try std.fmt.bufPrint(&script_buffer, ".zig-cache/tmp/{s}/s.gdb", .{tmp.sub_path});
    var image_buffer: [128]u8 = undefined;
    const image_path = try std.fmt.bufPrint(&image_buffer, ".zig-cache/tmp/{s}/fw.elf", .{tmp.sub_path});
    const request = try debug_front.wanted(&.{
        "ra8_emulator",
        image_path,
        "--cpu",
        "zig",
        "--debug-script",
        script_path,
    }).?;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(@as(u8, 0), try run(std.testing.allocator, std.testing.io, request, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "(ra8) run\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Breakpoint 1, 0x22000008") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "(ra8) bt\n#0") != null);
}

test "gdb serveStream interrupts .cont when 0x03 arrives queued behind $c#63" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "fw.elf", .data = build(&buffer) });
    var image_buffer: [128]u8 = undefined;
    const image_path = try std.fmt.bufPrint(&image_buffer, ".zig-cache/tmp/{s}/fw.elf", .{tmp.sub_path});
    var opened = try harness.open(std.testing.allocator, io, .{
        .elf_path = image_path,
        .files = session_files.cwd(file_ops.Ops),
    });
    defer opened.deinit();

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);

    try sock_ready.sendAll(io, client.socket.handle, "$c#63\x03$D#44", 1000);
    const end = try serveStream(io, opened.session(), opened.transport(), peer);
    try std.testing.expectEqual(rsp_dispatch.server.End.detached, end);
    peer.shutdown(io, .send) catch {};
    var rbuf: [64]u8 = undefined;
    var client_in = client.reader(io, &rbuf);
    var got: [64]u8 = undefined;
    const n = try client_in.interface.readSliceShort(&got);
    try std.testing.expect(std.mem.indexOf(u8, got[0..n], "+$T02thread:1;#") != null);
    try std.testing.expect(std.mem.indexOf(u8, got[0..n], "+$OK#9a") != null);
}

test "gdb serveStreamWithRv32 wires MultiArch and serves thread 3 RV32IMC" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    try tmp.dir.writeFile(io, .{ .sub_path = "fw.elf", .data = build(&buffer) });
    var image_buffer: [128]u8 = undefined;
    const image_path = try std.fmt.bufPrint(&image_buffer, ".zig-cache/tmp/{s}/fw.elf", .{tmp.sub_path});
    var opened = try harness.open(std.testing.allocator, io, .{
        .elf_path = image_path,
        .files = session_files.cwd(file_ops.Ops),
    });
    defer opened.deinit();

    var rv_buf: [256]u8 = @splat(0);
    var rv_ram: ra8_chip.core.riscv.bus.SliceRam = .{ .base = c6_sram_base, .data = &rv_buf };
    try rv_ram.loadWords(c6_sram_base, &.{ 0x00A0_0293, 0x0010_0073 });
    var rv_cpu: ra8_chip.core.riscv.cpu.Cpu = .{};
    rv_cpu.reset(c6_sram_base);

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);

    try sock_ready.sendAll(io, client.socket.handle, "$qfThreadInfo#bb$Hc3#de$s#73$D#44", 1000);
    const rv_target: rsp_dispatch.multi_arch.Rv32Target = .{ .cpu = &rv_cpu, .bus = rv_ram.bus() };
    const end = try serveStreamWithRv32(io, opened.session(), opened.transport(), rv_target, peer);
    try std.testing.expectEqual(rsp_dispatch.server.End.detached, end);
    try std.testing.expectEqual(@as(u32, 10), rv_cpu.readReg(5));
}
