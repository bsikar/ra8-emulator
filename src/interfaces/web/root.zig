//! `ra8_web`: reusable browser workbench (`ra8.web`, RA8EMU-1607).
//!
//! Exposes `serveWithRegistry`, `serveBuiltIn`, the multi-format PNG encoder
//! (`png`), SSIE PCM ring (`audio`), zero-dependency HTTP/1.1 + SSE server
//! (`server`, `http`, `http_io`, `http_routes`, `http_stream`), thread-safe
//! board-neutral `WebSession` (`session`), and default schema-driven HTML UI
//! (`ui_html`, overridable via `ServeOptions.html_override`).
const std = @import("std");

const BoardRegistry = @import("ra8_board").BoardRegistry;

pub const audio = @import("audio.zig");
pub const http = @import("http.zig");
pub const http_io = @import("http_io.zig");
pub const http_routes = @import("http_routes.zig");
pub const http_security = @import("http_security.zig");
pub const http_stream = @import("http_stream.zig");
pub const png = @import("png.zig");
pub const server = @import("server.zig");
pub const session = @import("session.zig");
pub const session_json = @import("session_json.zig");
pub const session_media = @import("session_media.zig");
pub const session_ops = @import("session_ops.zig");
pub const session_vtable = @import("session_vtable.zig");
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
};

const PumpCtx = struct {
    ws: *session.WebSession,
    io: std.Io,
    stopping: *std.atomic.Value(bool),
    interval_ms: u32,

    fn run(self: *PumpCtx) void {
        const ms: i64 = @max(self.interval_ms, 1);
        while (!self.stopping.load(.acquire)) {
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
/// server stops.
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

    std.debug.print(
        "ra8 web workbench listening on http://{s}:{d}/ (board={s})\n",
        .{ opts.bind, srv.port(), opts.board_name },
    );

    var pump_stop: std.atomic.Value(bool) = .init(false);
    var pump_ctx: PumpCtx = .{
        .ws = ws,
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
    _ = http;
    _ = http_io;
    _ = http_routes;
    _ = http_security;
    _ = http_stream;
    _ = png;
    _ = server;
    _ = session;
    _ = session_json;
    _ = session_media;
    _ = session_ops;
    _ = session_vtable;
    _ = ui_html;
}
