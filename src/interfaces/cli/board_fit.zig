//! The board a run asks for on its command line, fitted before anything
//! loads: its part, its card, its panel contacts, its cell and the stick in
//! its USB jack (RA8EMU-592: out of main so the engine and Zig paths share
//! it). Each piece refuses on its own terms and says so; this only puts them
//! in order.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const camera_source = @import("camera_source.zig");
const chip_catalog = @import("ra8_chip").core.machine.catalog;
const cli = @import("cli.zig");
const host_sock = @import("ra8_host").sock;
const host_worker = @import("ra8_host").worker;
const pacing = @import("ra8_session").run.pacing;
const Part = @import("ra8_chip").core.part.Part;
const parts_dir = @import("ra8_rpc").parts_dir;
const profile = @import("ra8_board").profile;
const request = @import("ra8_components").request;
const rtc_start = @import("ra8_session").rtc.start;
const RunPolicy = @import("ra8_session").run.policy.RunPolicy;
const tape_dir = @import("ra8_host").tape_dir;
const usb_disk_option = @import("usb_disk_option.zig");
const usbip_export = @import("ra8_usbip").exported;

/// A replay that met a request it has no recording for fails the run.
pub fn tapeVerdict(board: *const Board, code: u8) u8 {
    const misses = board.c6.tapeMisses();
    if (misses == 0) return code;
    std.debug.print("net-replay: {d} request(s) had no recording\n", .{misses});
    return if (code == 0) 1 else code;
}

/// What the run asked for on top of the board: `--speed` paces it against
/// the host clock and `--run-for` arms the soak (RA8EMU-1047).
pub fn policy(board: *const Board, io: std.Io, options: cli.Options) RunPolicy {
    var asked: RunPolicy = .{};
    asked.soak.armed = options.run_for;
    if (options.speed) |factor| pacing.attachHost(&asked.pacing, board.time.base.now(), io, factor);
    return asked;
}

/// Resolve `--parts-dir DIR` into `options` (allocating resolved paths on `allocator`).
/// Explicit CLI flags (`--part`, `--board-profile`, `--sd-image`) always take precedence.
pub fn applyPartsDir(allocator: std.mem.Allocator, io: std.Io, options: *cli.Options) !void {
    const dir = options.parts_dir orelse return;
    const loaded = parts_dir.load(allocator, io, dir) catch |err| {
        std.debug.print("--parts-dir {s}: {s}\n", .{ dir, @errorName(err) });
        return err;
    };
    const m = loaded.manifest;
    if (!options.part_set and options.machine == null and m.base_mcu.len > 0) {
        const chosen = chip_catalog.find(m.base_mcu) orelse {
            std.debug.print("--parts-dir {s}: unknown base_mcu '{s}'\n", .{ dir, m.base_mcu });
            return error.UnknownPart;
        };
        options.machine = chosen;
        options.part = chosen.part;
    }
    applyPartsMedia(options, loaded);
    for (m.attachItems()) |ask| {
        if (options.attach_count >= options.attaches.len) return error.TooManyAttaches;
        options.attaches[options.attach_count] = ask;
        options.attach_count += 1;
    }
}

fn applyPartsMedia(options: *cli.Options, loaded: parts_dir.Loaded) void {
    if (options.board_profile == null) options.board_profile = loaded.profile_path;
    if (options.sdhi.image == null and options.sdhi.dir == null and options.sdhi.app_count == 0) {
        if (loaded.sd_image_path) |img| {
            options.sdhi.image = img;
            options.sdhi.writable = options.sdhi.writable or loaded.manifest.sd_writable;
        }
    }
    if (options.camera.kind == .gradient and !options.history.camera_set) {
        if (loaded.camera_image_path) |img| {
            options.camera = .{ .kind = .image, .arg = img };
        }
    }
}

pub fn fit(board: *Board, allocator: std.mem.Allocator, io: std.Io, options: cli.Options) !void {
    if (options.history.camera_set or options.camera.kind != .gradient) {
        std.debug.print("--camera-source requires Session history; raw Board keeps no camera history\n", .{});
        return error.CameraRequiresSession;
    }
    const chosen = options.resolvedMachine();
    board.machine = chosen;
    board.part = chosen.part;
    board.memory_monitors = .{ .cms = options.cms, .sfs = options.sfs };
    board.wire.click = options.click;
    // A run's RTC counts virtual time (RA8EMU-185): with idle fast-forward a
    // sleeping core reaches the next second edge, so the geared clock the
    // corpus was first recorded on is only kept for the RTC's own tests.
    board.clock.pace.mode = .virtual;
    if (options.rtc_start) |start| board.clock.seed(try rtc_start.resolve(start, io));
    board.panel_vsync = options.panel_vsync;
    const profile_fits = try loadProfile(
        allocator,
        io,
        options.board_profile,
        chosen.part,
        chosen.memory.attach_ra8_blocks,
    );
    profile_fits.applyFrontPanel(&board.pins, &board.touch_input);
    board.external_memory = profile_fits.memory;
    if (chosen.memory.has_external) try board.nor.resize(profile_fits.memory.ospi.size);
    var asks: [profile.max_fits + request.max]request.Request = undefined;
    var count: usize = 0;
    for (profile_fits.fits[0..profile_fits.count]) |fitted| {
        if (options.detach_c6 and std.mem.eql(u8, fitted.name, "c6")) continue;
        asks[count] = fitted;
        count += 1;
    }
    @memcpy(asks[count .. count + options.attach_count], options.attaches[0..options.attach_count]);
    count += options.attach_count;
    board.asks.keep(allocator, asks[0..count]);
    if (options.usb_loop) board.usb.loopBack();
    board.c6.useIo(io);
    board.c6.useNet(.of(host_sock));
    board.c6.useWorker(.of(host_worker));
    if (options.net_tape) |spec| board.c6.useTape(
        .init(
            spec.mode,
            .of(tape_dir, try tape_dir.open(io, spec.dir, spec.mode == .record)),
        ),
    );
    board.capture.source = try camera_source.open(allocator, io, options.camera, &board.wire.sensor.format);
    try cli.card.setup.prepare(
        board,
        io,
        options.trace_sd,
        options.sd_path,
        options.sd_size_mb,
        options.sd_new,
        options.sd_label,
    );
    try cli.card.setup.prepareSdhi(board, io, options.sdhi);
    queueTouches(board, options);
    if (options.touch_in) |path| board.touch_input.source = try cli.host.bytes.open(io, "--touch @", path);
    if (options.input_script) |path| {
        const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
        defer allocator.free(content);
        try board.input_script.parse(content);
    }
    try setBattery(board, options);
    try usb_disk_option.apply(&board.usb, allocator, io, options.usb_disk);
    try usbip_export.run.install(&board.usb, allocator, io, options.usbip);
}

/// Put the contacts the command line asked for on the touch panel. The queue
/// is the same depth as the flag allows, so nothing here can overflow it.
fn queueTouches(board: *Board, options: cli.Options) void {
    for (options.touches[0..options.touch_count]) |contact| {
        board.wire.panel.queue(contact) catch return;
    }
}

/// Tell the fuel gauge what is in the battery. A state-of-charge over full
/// is refused here rather than clamped into a number nothing measured.
fn setBattery(board: *Board, options: cli.Options) !void {
    board.wire.gauge.setBattery(options.battery) catch |err| {
        std.debug.print("--battery {d}: not a state-of-charge a cell can hold\n", .{options.battery.soc_pct});
        return err;
    };
}

/// Load a selected profile, or the shipped default for `which`.
fn loadProfile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: ?[]const u8,
    which: Part,
    attach_ra8: bool,
) !profile.Profile {
    const profile_path = path orelse return profile.resolveForPart(null, which, attach_ra8);
    const contents = try std.Io.Dir.cwd().readFileAlloc(io, profile_path, allocator, .limited(64 * 1024));
    return profile.parse(contents);
}

test "applyPartsDir wires camera_image and accepts more than 4 catalog attaches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_abs = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena.allocator());
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "parts.toml",
        .data =
        \\[board]
        \\base_mcu = "ra8e1"
        \\camera_image = "frame.ppm"
        \\attach = "led@gpio:P100"
        \\attach = "led@gpio:P101"
        \\attach = "led@gpio:P102"
        \\attach = "led@gpio:P103"
        \\attach = "led@gpio:P104"
        \\attach = "led@gpio:P105"
        ,
    });
    var options: cli.Options = .{ .parts_dir = dir_abs };
    try applyPartsDir(arena.allocator(), std.testing.io, &options);
    try std.testing.expectEqual(@as(usize, 6), options.attach_count);
    try std.testing.expectEqual(@as(usize, 16), request.max);
    try std.testing.expectEqual(options.camera.kind, .image);
    try std.testing.expect(std.mem.endsWith(u8, options.camera.arg, "frame.ppm"));
}
