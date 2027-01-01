//! `ra8_web`: reusable browser workbench (`ra8.web`, RA8EMU-1607).
//!
//! Exposes `serveWithRegistry`, `serveBuiltIn`, the multi-format PNG encoder
//! (`png`), SSIE0/1 PCM ring (`audio`), UART/SWO/RTT serial ring (`serial_tap`),
//! GPIO/LED trace ring (`gpio_tap`), zero-dependency HTTP/1.1 + SSE server
//! (`server`, `http`, `http_io`, `http_routes`, `http_stream`, `http_debug`),
//! thread-safe board-neutral `WebSession` (`session`), and Editorial Slate
//! schema-driven HTML/CSS/JS UI (`ui_html`, `ui_assets`).
const builtin = @import("builtin");
const std = @import("std");

const BoardRegistry = @import("ra8_board").BoardRegistry;
const win32 = @import("ra8_host").win32;

pub const audio = @import("audio.zig");
pub const gpio_tap = @import("gpio_tap.zig");
pub const http = @import("http.zig");
pub const http_assets = @import("http_assets.zig");
pub const http_debug = @import("http_debug.zig");
pub const http_head = @import("http_head.zig");
pub const http_io = @import("http_io.zig");
pub const http_routes = @import("http_routes.zig");
pub const http_security = @import("http_security.zig");
pub const http_sock = @import("http_sock.zig");
pub const http_stream = @import("http_stream.zig");
pub const png = @import("png.zig");
pub const serial_tap = @import("serial_tap.zig");
pub const server = @import("server.zig");
pub const session = @import("session.zig");
pub const session_cache = @import("session_cache.zig");
pub const session_debug = @import("session_debug.zig");
pub const session_handle = @import("session_handle.zig");
pub const session_idle_elf = @import("session_idle_elf.zig");
pub const session_inspect = @import("session_inspect.zig");
pub const session_json = @import("session_json.zig");
pub const session_media = @import("session_media.zig");
pub const session_ops = @import("session_ops.zig");
pub const session_vtable = @import("session_vtable.zig");
pub const ui_assets = @import("ui_assets.zig");
pub const ui_html = @import("ui_html.zig");

pub const ServeOptions = struct {
    bind: []const u8 = server.default_bind,
    port: u16 = server.default_port,
    board_name: []const u8 = "ra8d2",
    auth_token: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
    allowed_origins: []const []const u8 = &.{},
    html_override: ?[]const u8 = null,
    cpu0_elf: ?[]const u8 = null,
    cpu0_name: []const u8 = "cpu0.elf",
    cpu1_elf: ?[]const u8 = null,
    cpu1_name: []const u8 = "cpu1.elf",
    cpu0_elf_path: ?[]const u8 = null,
    cpu1_elf_path: ?[]const u8 = null,
    sd_image_path: ?[]const u8 = null,
    sd_writable: bool = false,
    paused: bool = false,
    cpu0_insns_per_ms: u64 = 250_000,
    cpu1_insns_per_ms: u64 = 20_000,
    tick_ms: u32 = 10,
    png_compression: png.Compression = .fast,
    pump_interval_ms: u32 = 10,
    history_frames: u32 = 64,
};

var signal_stop: std.atomic.Value(bool) = .init(false);

fn installSignalHandlers() void {
    signal_stop.store(false, .release);
    if (comptime builtin.os.tag == .windows) {
        _ = win32.SetConsoleCtrlHandler(onConsoleStop, .TRUE);
        return;
    }
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onPosixStop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
}

fn onPosixStop(_: std.posix.SIG) callconv(.c) void {
    signal_stop.store(true, .release);
}

fn onConsoleStop(_: win32.DWORD) callconv(.winapi) win32.BOOL {
    signal_stop.store(true, .release);
    return .TRUE;
}

const PumpCtx = struct {
    ws: *session.WebSession,
    srv: *server.Server,
    io: std.Io,
    stopping: *std.atomic.Value(bool),
    interval_ms: u32,

    fn run(self: *PumpCtx) void {
        const ms: i64 = @max(self.interval_ms, 1);
        while (!self.stopping.load(.acquire)) {
            if (signal_stop.load(.acquire)) {
                self.srv.stop();
                break;
            }
            _ = self.ws.tick() catch |err| {
                std.log.warn("web pump tick error: {s}", .{@errorName(err)});
            };
            const d: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake };
            d.sleep(self.io) catch |err| std.log.debug("web pump sleep: {s}", .{@errorName(err)});
        }
    }
};

/// Serve a live browser workbench backed by `registry` (supporting both
/// built-in MCUs/boards and any registered `CustomPart`). Blocks until the
/// server stops or receives `SIGINT`/`SIGTERM` / Ctrl+C (`RA8EMU-1730`).
pub fn serveWithRegistry(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *const BoardRegistry,
    opts: ServeOptions,
) !void {
    const ws = try session.WebSession.init(allocator, .{
        .io = io,
        .board_name = opts.board_name,
        .registry = registry,
        .cpu0_elf = opts.cpu0_elf,
        .cpu0_name = opts.cpu0_name,
        .cpu1_elf = opts.cpu1_elf,
        .cpu1_name = opts.cpu1_name,
        .cpu0_elf_path = opts.cpu0_elf_path,
        .cpu1_elf_path = opts.cpu1_elf_path,
        .sd_image_path = opts.sd_image_path,
        .sd_writable = opts.sd_writable,
        .paused = opts.paused,
        .cpu0_insns_per_ms = opts.cpu0_insns_per_ms,
        .cpu1_insns_per_ms = opts.cpu1_insns_per_ms,
        .tick_ms = opts.tick_ms,
        .png_compression = opts.png_compression,
        .history_frames = opts.history_frames,
    });
    defer ws.deinit();

    var srv = try server.Server.init(allocator, io, .{
        .bind = opts.bind,
        .port = opts.port,
        .ui_html = opts.html_override orelse ui_html.default_html,
        .auth_token = opts.auth_token,
        .allowed_hosts = opts.allowed_hosts,
        .allowed_origins = opts.allowed_origins,
        .max_sd_bytes = ws.maxSdUploadBytes(),
    }, ws.handle());
    defer srv.deinit();

    installSignalHandlers();

    const auth_hint = if (opts.auth_token != null) "enabled (Bearer / cookie login)" else "disabled (loopback)";
    std.debug.print(
        "ra8 web workbench listening on http://{s}:{d}/ (board={s}, auth={s}, history={d})\n",
        .{ opts.bind, srv.port(), opts.board_name, auth_hint, opts.history_frames },
    );

    var pump_stop: std.atomic.Value(bool) = .init(false);
    var pump_ctx: PumpCtx = .{
        .ws = ws,
        .srv = &srv,
        .io = io,
        .stopping = &pump_stop,
        .interval_ms = opts.pump_interval_ms,
    };
    const pump_thread = try std.Thread.spawn(.{}, PumpCtx.run, .{&pump_ctx});
    defer {
        pump_stop.store(true, .release);
        pump_thread.join();
    }

    try srv.run();
}

/// Convenience wrapper for built-in boards without custom registry entries.
pub fn serveBuiltIn(allocator: std.mem.Allocator, io: std.Io, opts: ServeOptions) !void {
    const reg = BoardRegistry.init();
    try serveWithRegistry(allocator, io, &reg, opts);
}

test {
    _ = audio;
    _ = gpio_tap;
    _ = http;
    _ = http_assets;
    _ = http_debug;
    _ = http_head;
    _ = http_io;
    _ = http_routes;
    _ = http_security;
    _ = http_sock;
    _ = http_stream;
    _ = png;
    _ = serial_tap;
    _ = server;
    _ = session;
    _ = session_cache;
    _ = session_debug;
    _ = session_handle;
    _ = session_idle_elf;
    _ = session_inspect;
    _ = session_json;
    _ = session_media;
    _ = session_ops;
    _ = session_vtable;
    _ = ui_assets;
    _ = ui_html;
}
