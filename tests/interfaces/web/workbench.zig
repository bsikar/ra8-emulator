//! End-to-end HTTP + WebSession integration tests for `ra8.web` (RA8EMU-1607):
//! - Sparse 4 GiB `DiskCard` + streaming FAT32 upload/listing
//! - `BoardRegistry` `CustomPart` with `DisplaySnapshot.format`/`.refresh_gen`,
//!   `DisplayOps.touchPendingFn`, `StorageOps`, and declarative `ControlDescriptor`
//! - Auth (Bearer + cookie login redirect) + CSP headers + HTML override
//! - Dynamic geometry `X-Frame-*` PNG frames (RGB565 + 304 polling)
//! - SSE `/api/events` streaming, `/api/audio` PCM streaming, and dynamic touch
const std = @import("std");

const ra8 = @import("ra8");

const cp = ra8.board.custom_part;
const web = ra8.web;

const DemoPart = struct {
    width: u16 = 320,
    height: u16 = 240,
    refresh_gen: u64 = 1,
    touch_pending: bool = false,
    last_touch_x: u16 = 0,
    last_touch_y: u16 = 0,
    slider_val: i64 = 50,
    toggle_val: bool = false,
    select_mode: [16]u8 = @splat(0),
    select_len: usize = 0,
    fb_rgb565: [320 * 240 * 2]u8 = @splat(0),

    fn mount(_: ?*anyopaque, allocator: std.mem.Allocator, _: *cp.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(DemoPart);
        self.* = .{};
        // Fill framebuffer with RGB565 blue (0x001F).
        for (0..320 * 240) |i| {
            std.mem.writeInt(u16, self.fb_rgb565[i * 2 ..][0..2], 0x001F, .little);
        }
        return self;
    }

    fn unmount(inst: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        allocator.destroy(self);
    }

    fn dispSnap(inst: *anyopaque) cp.DisplaySnapshot {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        return .{
            .width = self.width,
            .height = self.height,
            .format = .rgb565,
            .refreshes = @intCast(self.refresh_gen),
            .refresh_gen = self.refresh_gen,
            .frontlight = .{ .cool_level = 300, .warm_level = 150, .enabled = true },
        };
    }

    fn copyFrame(inst: *anyopaque, dst: []u8) usize {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        const n = @min(dst.len, self.fb_rgb565.len);
        @memcpy(dst[0..n], self.fb_rgb565[0..n]);
        return n;
    }

    fn injectTouch(inst: *anyopaque, pt: cp.TouchPoint) bool {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        self.last_touch_x = pt.x;
        self.last_touch_y = pt.y;
        self.touch_pending = pt.action != .up;
        return true;
    }

    fn touchPending(inst: *anyopaque) bool {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        return self.touch_pending;
    }

    fn storageSnap(_: *anyopaque) cp.StorageSnapshot {
        return .{ .present = true, .mounted = true, .capacity_bytes = 4 * 1024 * 1024 * 1024 };
    }

    fn audioSnap(_: *anyopaque) cp.AudioSnapshot {
        return .{ .sample_rate_hz = 48_000, .bit_depth = 16, .muted = false, .route = "hp_se" };
    }

    fn control(inst: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *DemoPart = @ptrCast(@alignCast(inst));
        if (std.mem.eql(u8, cmd, "backlight.level")) {
            self.slider_val = std.fmt.parseInt(i64, arg, 10) catch return error.InvalidArgument;
            self.refresh_gen += 1;
            return std.fmt.bufPrint(out_buf, "level={d}", .{self.slider_val}) catch "ok";
        }
        if (std.mem.eql(u8, cmd, "amp.mute")) {
            self.toggle_val = std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true");
            return if (self.toggle_val) "muted" else "unmuted";
        }
        if (std.mem.eql(u8, cmd, "pd.contract")) {
            const n = @min(arg.len, self.select_mode.len);
            @memcpy(self.select_mode[0..n], arg[0..n]);
            self.select_len = n;
            return std.fmt.bufPrint(out_buf, "pd={s}", .{arg}) catch "ok";
        }
        return error.UnsupportedControl;
    }

    const controls = [_]cp.ControlDescriptor{
        .{
            .cmd = "backlight.level",
            .label = "Backlight",
            .kind = .slider,
            .group = "Display",
            .default_arg = "50",
            .min = 0,
            .max = 100,
            .step = 5,
            .unit = "%",
        },
        .{ .cmd = "amp.mute", .label = "Mute Amp", .kind = .toggle, .group = "Audio", .default_arg = "0" },
        .{
            .cmd = "pd.contract",
            .label = "USB-PD",
            .kind = .select,
            .group = "Power",
            .default_arg = "5v",
            .options = &.{ "0v", "5v", "20v" },
        },
    };

    const vtable: cp.VTable = .{
        .mountFn = mount,
        .unmountFn = unmount,
        .display = .{
            .snapshotFn = dispSnap,
            .copyFrameFn = copyFrame,
            .injectTouchFn = injectTouch,
            .touchPendingFn = touchPending,
        },
        .audio = .{ .snapshotFn = audioSnap },
        .storage = .{ .snapshotFn = storageSnap },
        .controlFn = control,
    };

    const spec: cp.CustomPart = .{
        .name = "demo-rgb-board",
        .label = "Demo RGB565 Board",
        .base_mcu = "ra8p1",
        .panel_dims = .{ .width = 320, .height = 240, .kind = .rgb565 },
        .controls = &controls,
        .vtable = &vtable,
    };
};

fn httpRequest(gpa: std.mem.Allocator, io: std.Io, addr: std.Io.net.IpAddress, raw_req: []const u8) ![]u8 {
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(raw_req);
    try sw.interface.flush();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rbuf: [2048]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch break;
        try out.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }
    return out.toOwnedSlice(gpa);
}

test "web workbench serves CustomPart RGB565 PNG, ControlDescriptor schema, auth/CSP, SSE, audio, and 4 GiB sparse SD" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const sd_path = try std.fmt.allocPrint(gpa, "{s}/sparse4g.img", .{dir_path});
    defer gpa.free(sd_path);

    const four_gib: u64 = 4 * 1024 * 1024 * 1024;
    {
        const f = try ra8.host.sparse_disk.PositionalDisk.createSparse(gpa, io, sd_path, four_gib);
        f.close();
    }

    var reg = ra8.board.BoardRegistry.init();
    try reg.register(&DemoPart.spec);

    const ws = try web.session.WebSession.init(gpa, .{
        .io = io,
        .board_name = "demo-rgb-board",
        .registry = &reg,
        .sd_image_path = sd_path,
        .sd_writable = true,
        .cpu0_insns_per_ms = 200,
        .tick_ms = 5,
    });
    defer ws.deinit();

    // Push a stereo audio frame into the live SSIE tap ring to verify /api/audio streaming.
    ws.audio_tap.pushStereoFrame(1234, -4321);

    var srv = try web.server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<!DOCTYPE html><html><body>custom-shell</body></html>",
        .auth_token = "wb-secret-42",
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 60,
        .max_sd_bytes = ws.maxSdUploadBytes(),
    }, ws.handle());
    defer srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *web.server.Server) void {
            s.run() catch |err| std.log.warn("workbench test server: {s}", .{@errorName(err)});
        }
    }.run, .{&srv});
    defer {
        srv.stop();
        srv_thread.join();
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", srv.port());

    // 1. Reject ?token= query leak, authenticate via POST /api/auth/login, verify CSP + HTML override
    {
        const qleak = try httpRequest(gpa, io, addr, "GET /?token=wb-secret-42 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(qleak);
        try std.testing.expect(std.mem.indexOf(u8, qleak, "400 Bad Request") != null);
        try std.testing.expect(std.mem.indexOf(u8, qleak, "Set-Cookie:") == null);

        const login_body = "{\"token\":\"wb-secret-42\"}";
        const login_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/auth/login HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ login_body.len, login_body },
        );
        defer gpa.free(login_req);
        const login_resp = try httpRequest(gpa, io, addr, login_req);
        defer gpa.free(login_resp);
        try std.testing.expect(std.mem.indexOf(u8, login_resp, "200 OK") != null);
        try std.testing.expect(
            std.mem.indexOf(u8, login_resp, "Set-Cookie: ra8_web_token=wb-secret-42; HttpOnly; SameSite=Strict") != null,
        );

        const idx = try httpRequest(
            gpa,
            io,
            addr,
            "GET / HTTP/1.1\r\nHost: localhost\r\nCookie: ra8_web_token=wb-secret-42\r\n\r\n",
        );
        defer gpa.free(idx);
        try std.testing.expect(std.mem.indexOf(u8, idx, "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, idx, "Content-Security-Policy:") != null);
        try std.testing.expect(std.mem.indexOf(u8, idx, "custom-shell") != null);
    }

    // 2. Status JSON surfaces declarative ControlDescriptor schema + 4 GiB sparse SD metadata
    {
        const st = try httpRequest(
            gpa,
            io,
            addr,
            "GET /api/status HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        defer gpa.free(st);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"backlight.level\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"amp.mute\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"pd.contract\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"disk_backed\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"width\":320,\"height\":240") != null);
    }

    // 3. Schema-driven ControlDescriptor dispatch mutates CustomPart and increments refresh_gen
    {
        const body = "{\"cmd\":\"backlight.level\",\"arg\":\"75\"}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /api/control HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n" ++
                "Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ body.len, body },
        );
        defer gpa.free(req);
        const resp = try httpRequest(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"result\":\"level=75\"") != null);
    }

    // 4. RGB565 frame PNG with X-Frame-* headers + 304 Not Modified polling
    {
        const fresp = try httpRequest(
            gpa,
            io,
            addr,
            "GET /api/frame HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        defer gpa.free(fresp);
        try std.testing.expect(std.mem.indexOf(u8, fresp, "X-Frame-Gen: 2") != null);
        try std.testing.expect(std.mem.indexOf(u8, fresp, "X-Frame-Width: 320") != null);
        try std.testing.expect(std.mem.indexOf(u8, fresp, "X-Frame-Height: 240") != null);
        try std.testing.expect(std.mem.indexOf(u8, fresp, "X-Frame-Format: rgb565") != null);
        const sep = std.mem.indexOf(u8, fresp, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const body = fresp[sep + 4 ..];
        try std.testing.expectEqualSlices(u8, &web.png.png_signature, body[0..8]);

        const f304 = try httpRequest(
            gpa,
            io,
            addr,
            "GET /api/frame?after=2 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        defer gpa.free(f304);
        try std.testing.expect(std.mem.indexOf(u8, f304, "304 Not Modified") != null);
    }

    // 5. Audio PCM streaming returns pushed stereo samples
    {
        const aresp = try httpRequest(
            gpa,
            io,
            addr,
            "GET /api/audio?since=0 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        defer gpa.free(aresp);
        try std.testing.expect(std.mem.indexOf(u8, aresp, "X-Audio-Seq: 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, aresp, "X-Audio-Rate: 48000") != null);
        const sep = std.mem.indexOf(u8, aresp, "\r\n\r\n") orelse return error.TestUnexpectedResult;
        const pcm = aresp[sep + 4 ..];
        try std.testing.expectEqual(@as(usize, 4), pcm.len);
        try std.testing.expectEqual(@as(i16, 1234), std.mem.readInt(i16, pcm[0..2], .little));
        try std.testing.expectEqual(@as(i16, -4321), std.mem.readInt(i16, pcm[2..4], .little));
    }

    // 6. Streaming upload to 4 GiB sparse FAT32 SD image + /api/sd/list verification
    {
        const payload = "sparse-4g-web-upload-payload";
        const ureq = try std.fmt.allocPrint(
            gpa,
            "POST /api/sd/upload?path=DOCS%2Fhello_long_name.txt HTTP/1.1\r\nHost: localhost\r\n" ++
                "Authorization: Bearer wb-secret-42\r\nContent-Type: application/octet-stream\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ payload.len, payload },
        );
        defer gpa.free(ureq);
        const uresp = try httpRequest(gpa, io, addr, ureq);
        defer gpa.free(uresp);
        try std.testing.expect(std.mem.indexOf(u8, uresp, "200 OK") != null);

        const lresp = try httpRequest(
            gpa,
            io,
            addr,
            "GET /api/sd/list HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        defer gpa.free(lresp);
        try std.testing.expect(std.mem.indexOf(u8, lresp, "DOCS/hello_long_name.txt") != null);
    }

    // 7. SSE /api/events delivers initial state frame promptly
    {
        const sse = try addr.connect(io, .{ .mode = .stream });
        defer sse.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = sse.writer(io, &wbuf);
        try sw.interface.writeAll(
            "GET /api/events HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wb-secret-42\r\n\r\n",
        );
        try sw.interface.flush();
        var rbuf: [1024]u8 = undefined;
        var sr = sse.reader(io, &rbuf);
        const first = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, first, "text/event-stream") != null);
        sr.interface.toss(first.len);
    }
}

test "web workbench serves debugger, time-travel, serial, memory, MMIO, GPIO/LEDs, ELF validation, and fast SSE reuse" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const ws = try web.session.WebSession.init(gpa, .{
        .io = io,
        .board_name = "ra8d2",
        .cpu0_insns_per_ms = 200,
        .tick_ms = 5,
        .history_frames = 16,
    });
    defer ws.deinit();

    var srv = try web.server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = web.ui_html.default_html,
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 5000,
        .max_sse_conns = 2,
    }, ws.handle());
    defer srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *web.server.Server) void {
            s.run() catch |err| std.log.warn("workbench v2 test server: {s}", .{@errorName(err)});
        }
    }.run, .{&srv});
    defer {
        srv.stop();
        srv_thread.join();
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", srv.port());

    // 1. Editorial Slate PWA assets & strict CSP
    for ([_][]const u8{ "/", "/app.css", "/app.js", "/favicon.ico", "/manifest.webmanifest", "/sw.js" }) |p| {
        const req = try std.fmt.allocPrint(gpa, "GET {s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{p});
        defer gpa.free(req);
        const resp = try httpRequest(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
    }

    // 2. Debugger: state, disasm, step, breakpoint add/remove, and time-travel snapshot/rewind
    {
        const st = try httpRequest(gpa, io, addr, "GET /api/debug/state?core=cpu0 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(st);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"regs\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, st, "\"history\":") != null);

        const dis = try httpRequest(gpa, io, addr, "GET /api/debug/disasm?core=cpu0&count=8 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(dis);
        try std.testing.expect(std.mem.indexOf(u8, dis, "\"rows\":") != null);

        const step_body = "{\"core\":\"cpu0\",\"count\":2}";
        const step_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/debug/step HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ step_body.len, step_body },
        );
        defer gpa.free(step_req);
        const step_resp = try httpRequest(gpa, io, addr, step_req);
        defer gpa.free(step_resp);
        try std.testing.expect(std.mem.indexOf(u8, step_resp, "\"steps\":2") != null);

        const cap_body = "{\"action\":\"capture\"}";
        const cap_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/debug/rewind HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ cap_body.len, cap_body },
        );
        defer gpa.free(cap_req);
        const cap_resp = try httpRequest(gpa, io, addr, cap_req);
        defer gpa.free(cap_resp);
        try std.testing.expect(std.mem.indexOf(u8, cap_resp, "200 OK") != null);

        const back_body = "{\"action\":\"back\"}";
        const back_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/debug/rewind HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ back_body.len, back_body },
        );
        defer gpa.free(back_req);
        const back_resp = try httpRequest(gpa, io, addr, back_req);
        defer gpa.free(back_resp);
        try std.testing.expect(std.mem.indexOf(u8, back_resp, "200 OK") != null);
    }

    // 3. Serial console (UART/SWO/RTT) + TX
    {
        ws.serial_tap.pushSlice(.uart, 8, "boot ok\n");
        const sresp = try httpRequest(gpa, io, addr, "GET /api/serial?since=0&channel=all HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(sresp);
        try std.testing.expect(std.mem.indexOf(u8, sresp, "boot ok") != null);

        const tx_body = "{\"channel\":8,\"text\":\"help\\n\"}";
        const tx_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/serial/tx HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ tx_body.len, tx_body },
        );
        defer gpa.free(tx_req);
        const tx_resp = try httpRequest(gpa, io, addr, tx_req);
        defer gpa.free(tx_resp);
        try std.testing.expect(std.mem.indexOf(u8, tx_resp, "200 OK") != null);
    }

    // 4. Memory hex, MMIO browser, GPIO/LEDs
    {
        const mresp = try httpRequest(gpa, io, addr, "GET /api/debug/memory?core=cpu0&addr=0x22000000&len=16 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(mresp);
        try std.testing.expect(std.mem.indexOf(u8, mresp, "\"hex\":") != null);

        const mmio = try httpRequest(gpa, io, addr, "GET /api/debug/mmio HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(mmio);
        try std.testing.expect(std.mem.indexOf(u8, mmio, "\"blocks\":") != null);

        const gpio = try httpRequest(gpa, io, addr, "GET /api/debug/gpio?since=0 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(gpio);
        try std.testing.expect(std.mem.indexOf(u8, gpio, "\"leds\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, gpio, "\"led1\"") != null);
    }

    // 5. Truncated ELF returns 400 Bad Request even with reboot=0 (RA8EMU-1751)
    {
        var bad_elf: [128]u8 = @splat(0);
        @memcpy(bad_elf[0..4], "\x7fELF");
        bad_elf[4] = 1;
        bad_elf[5] = 1;
        std.mem.writeInt(u16, bad_elf[18..20], 40, .little);
        std.mem.writeInt(u32, bad_elf[28..32], 52, .little);
        std.mem.writeInt(u16, bad_elf[42..44], 32, .little);
        std.mem.writeInt(u16, bad_elf[44..46], 1, .little);
        std.mem.writeInt(u32, bad_elf[52..56], 1, .little);
        std.mem.writeInt(u32, bad_elf[56..60], 96, .little);
        std.mem.writeInt(u32, bad_elf[68..72], 999, .little);
        std.mem.writeInt(u32, bad_elf[72..76], 999, .little);
        const ereq = try std.fmt.allocPrint(
            gpa,
            "POST /api/elf?slot=cpu0&reboot=0&name=%E3%83%86%E3%82%B9%E3%83%88.elf HTTP/1.1\r\n" ++
                "Host: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ bad_elf.len, &bad_elf },
        );
        defer gpa.free(ereq);
        const eresp = try httpRequest(gpa, io, addr, ereq);
        defer gpa.free(eresp);
        try std.testing.expect(std.mem.indexOf(u8, eresp, "400 Bad Request") != null);
    }

    // 6. Fast SSE disconnect detection reuses slots well before 5000 ms keepalive (RA8EMU-1752)
    for (0..5) |_| {
        const sse = try addr.connect(io, .{ .mode = .stream });
        var wbuf: [256]u8 = undefined;
        var sw = sse.writer(io, &wbuf);
        try sw.interface.writeAll("GET /api/events HTTP/1.1\r\nHost: localhost\r\n\r\n");
        try sw.interface.flush();
        var rbuf: [1024]u8 = undefined;
        var sr = sse.reader(io, &rbuf);
        const first = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, first, "text/event-stream") != null);
        sr.interface.toss(first.len);
        sse.close(io);
        const d: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(40), .clock = .awake };
        try d.sleep(io);
    }
}
