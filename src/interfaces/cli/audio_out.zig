//! `--audio-out PATH [--audio-rate HZ]` (RA8EMU-649, part of RA8EMU-570):
//! what SSIE0 transmitted during a Zig run, written as a WAV.
//!
//! A listener on SSIE0's shift (ssie.tap, RA8EMU-648) hands each sample to
//! the WAV recorder (RA8EMU-647) along with the board's virtual time. The
//! first sample fixes the stream's shape from SSICR. If DWL, FRM or PDTA
//! changes later, recording stops there and the report says so, because one
//! WAV can only hold one shape. A prohibited DWL is reported, not guessed.
//!
//! The model has no audio clock (no AUDIO_CLK and no CKDV divide), so the
//! rate is a flag with a 48 kHz default rather than something derived.
//! Container width follows DWL: 8 and 16 bits go out as 16-bit, 18 to 24 as
//! 24-bit, 32 as 32-bit. A narrower word is shifted up so full scale stays
//! full scale, and 8-bit WAV (which is unsigned) never comes up.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const ra8_board = @import("ra8_board");
const ra8_session = @import("ra8_session");
const ssie = @import("ra8_chip").periph.ssie;
const wav = @import("ra8_render").wav;
const world_flags = @import("world_flags.zig");

pub const default_rate: u32 = 48_000;

pub const Options = struct {
    path: ?[]const u8 = null,
    rate: u32 = default_rate,
};

/// Whether the argument at `index` was one of these flags; true walks
/// `index` past its value.
pub fn parse(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--audio-out")) {
        options.path = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--audio-rate")) {
        options.rate = try parseRate(try world_flags.next(argv, index));
    } else return false;
    return true;
}

fn parseRate(raw: []const u8) error{BadAudioRate}!u32 {
    if (raw.len == 0) return error.BadAudioRate;
    for (raw) |byte| {
        if (!std.ascii.isDigit(byte)) return error.BadAudioRate;
    }
    const rate = std.fmt.parseInt(u32, raw, 10) catch return error.BadAudioRate;
    if (rate == 0) return error.BadAudioRate;
    return rate;
}

/// Why recording stopped before the run did.
pub const Stop = enum {
    none,
    prohibited_dwl,
    shape_changed,
    bad_format,
    out_of_memory,

    fn said(self: Stop) []const u8 {
        return switch (self) {
            .none => "",
            .prohibited_dwl => "SSICR.DWL is the prohibited 111b",
            .shape_changed => "SSICR changed DWL, FRM or PDTA mid-stream",
            .bad_format => "the stream's format cannot be a WAV",
            .out_of_memory => "out of memory",
        };
    }
};

/// The WAV container width for `data_bits` significant bits.
fn container(data_bits: u6) u16 {
    if (data_bits <= 16) return 16;
    if (data_bits <= 24) return 24;
    return 32;
}

/// One sample's significant bits, moved up to fill its container.
pub fn widen(shape: ssie.tap.Shape, word: u32) u32 {
    const shift: u5 = @intCast(container(shape.data_bits) - shape.data_bits);
    return shape.value(word) << shift;
}

pub const Run = struct {
    options: Options = .{},
    allocator: std.mem.Allocator = std.heap.page_allocator,
    board: ?*Board = null,
    shape: ?ssie.tap.Shape = null,
    recorder: ?wav.Recorder = null,
    stop: Stop = .none,

    /// Start listening on SSIE0 when a path was asked for. `self` must stay
    /// put until `deinit`, because the listener points at it.
    pub fn arm(self: *Run, board: *Board, options: Options) void {
        self.options = options;
        if (options.path == null) return;
        self.board = board;
        board.audio.channels[0].addListener(.{ .context = self, .sample = hear }) catch |err| {
            std.log.warn("audio_out tap failed: {s}", .{@errorName(err)});
        };
    }

    pub fn deinit(self: *Run) void {
        if (self.board) |board| _ = board.audio.channels[0].removeListener(.{ .context = self, .sample = hear });
        if (self.recorder) |*recorder| recorder.deinit(self.allocator);
        self.board = null;
        self.recorder = null;
    }

    fn hear(context: *anyopaque, word: u32) void {
        const self: *Run = @ptrCast(@alignCast(context));
        self.take(word);
    }

    fn take(self: *Run, word: u32) void {
        if (self.stop != .none) return;
        const board = self.board.?;
        const now = ssie.tap.shape(board.audio.channels[0].ssicr) orelse return self.halt(.prohibited_dwl);
        if (self.shape) |was| {
            if (!std.meta.eql(was, now)) return self.halt(.shape_changed);
        } else {
            self.recorder = wav.Recorder.init(.{
                .rate = self.options.rate,
                .bits = container(now.data_bits),
                .channels = now.channels,
            }) catch return self.halt(.bad_format);
            self.shape = now;
        }
        const at = board.time.base.now();
        self.recorder.?.push(self.allocator, at, widen(now, word)) catch return self.halt(.out_of_memory);
    }

    fn halt(self: *Run, why: Stop) void {
        self.stop = why;
    }

    /// Write the WAV and say what went into it. A run where SSIE0 sent
    /// nothing writes no file, because a WAV needs a shape and nothing set one.
    pub fn finish(self: *Run, out: anytype, io: std.Io) !void {
        const path = self.options.path orelse return;
        const recorder = if (self.recorder) |*found| found else {
            const why = if (self.stop == .none) "SSIE0 sent no samples" else self.stop.said();
            return out.print("audio-out: {s}; {s} not written\n", .{ why, path });
        };
        writeFile(recorder, io, path) catch |err| {
            return out.print("audio-out: could not write {s}: {s}\n", .{ path, @errorName(err) });
        };
        const f = recorder.format;
        try out.print("audio-out: {d} sample(s), {d} Hz, {d}-bit, {d} channel(s), {d} silent, written to {s}\n", .{
            recorder.samples.items.len, f.rate, f.bits, f.channels, recorder.silent, path,
        });
        if (self.stop != .none) try out.print("audio-out: recording stopped early: {s}\n", .{self.stop.said()});
    }
};

/// Write a 16-bit PCM WAV file from a Virtual Lab `AudioRing` (RA8EMU-1460).
pub fn writePcmRingWav(ring: *const ra8_session.lab.audio_ring.AudioRing, path: []const u8, io: std.Io) !usize {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var staging: [4096]u8 = undefined;
    var writer = file.writer(io, &staging);
    const written = try ring.writeWav(&writer.interface);
    try writer.interface.flush();
    return written;
}

fn writeFile(recorder: *const wav.Recorder, io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var staging: [4096]u8 = undefined;
    var writer = file.writer(io, &staging);
    try recorder.write(&writer.interface);
    try writer.interface.flush();
}

const allocator = std.testing.allocator;
const ch0 = ssie.channelAddress(0);

fn ssicr(dwl: u32, frm: u32, right: bool) u32 {
    const shape = (dwl << ssie.tap.dwl_shift) | (frm << ssie.tap.frm_shift);
    return shape | (if (right) ssie.tap.pdta else 0) | ssie.field.ten;
}

fn send(board: *ra8_board.board.Board, words: []const u32) void {
    for (words) |word| {
        board.audio.write(ch0 + ssie.off_ssiftdr, 4, word);
    }
}

const Output = struct {
    dir: std.testing.TmpDir,
    path: []u8,
    said: std.Io.Writer.Allocating,

    fn init() !Output {
        var dir = std.testing.tmpDir(.{});
        errdefer dir.cleanup();
        const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(root);
        const path = try std.fs.path.join(allocator, &.{ root, "out.wav" });
        return .{ .dir = dir, .path = path, .said = .init(allocator) };
    }

    fn deinit(self: *Output) void {
        self.said.deinit();
        allocator.free(self.path);
        self.dir.cleanup();
    }

    fn file(self: *Output) ![]u8 {
        return self.dir.dir.readFileAlloc(std.testing.io, "out.wav", allocator, .limited(1 << 20));
    }
};

test "the flags take a path and a rate, and refuse a zero rate" {
    var options: Options = .{};
    const argv = [_][]const u8{ "--audio-out", "a.wav", "--audio-rate", "22050", "--audio-rate", "0" };
    var index: usize = 0;
    try std.testing.expect(try parse(&options, &argv, &index));
    index += 1;
    try std.testing.expect(try parse(&options, &argv, &index));
    try std.testing.expectEqualStrings("a.wav", options.path.?);
    try std.testing.expectEqual(@as(u32, 22050), options.rate);
    index += 1;
    try std.testing.expectError(error.BadAudioRate, parse(&options, &argv, &index));
    var other: usize = 0;
    try std.testing.expect(!try parse(&options, &.{"--frame-out"}, &other));
    for ([_][]const u8{ "+22050", "22_050", "-1", "abc", "999999999999" }) |bad| {
        var idx: usize = 0;
        const bad_argv = [_][]const u8{ "--audio-rate", bad };
        try std.testing.expectError(error.BadAudioRate, parse(&options, &bad_argv, &idx));
    }
}

test "containers: 8 and 16 go to 16, 18 to 24 go to 24, 32 stays 32" {
    const cases = [_][2]u16{ .{ 8, 16 }, .{ 16, 16 }, .{ 18, 24 }, .{ 20, 24 }, .{ 22, 24 }, .{ 24, 24 }, .{ 32, 32 } };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], container(@intCast(case[0])));
    }
    const twenty = ssie.tap.shape(ssicr(3, 0, true)).?;
    try std.testing.expectEqual(@as(u32, 0xABCD1 << 4), widen(twenty, 0x000A_BCD1));
}

test "a 16-bit I2S stream on SSIE0 is written as a stereo WAV at the asked rate" {
    var board = ra8_board.board.Board.init(allocator);
    defer board.deinit();
    var output = try Output.init();
    defer output.deinit();
    var run: Run = .{};
    run.arm(&board, .{ .path = output.path, .rate = 22050 });
    defer run.deinit();
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr(1, 0, true));
    send(&board, &.{ 0x1111, 0x2222, 0x3333, 0x4444 });
    try run.finish(&output.said.writer, std.testing.io);
    const bytes = try output.file();
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[22..24], .little));
    try std.testing.expectEqual(@as(u32, 22050), std.mem.readInt(u32, bytes[24..28], .little));
    try std.testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x11, 0x22, 0x22, 0x33, 0x33, 0x44, 0x44 }, bytes[44..]);
    try std.testing.expect(
        std.mem.indexOf(u8, output.said.written(), "4 sample(s), 22050 Hz, 16-bit, 2 channel(s), 0 silent") != null,
    );
}

test "samples a quiet stretch of virtual time skipped come out as silence" {
    var board = ra8_board.board.Board.init(allocator);
    defer board.deinit();
    var output = try Output.init();
    defer output.deinit();
    var run: Run = .{};
    run.arm(&board, .{ .path = output.path, .rate = 1000 });
    defer run.deinit();
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr(1, 0, true));
    send(&board, &.{ 0x1111, 0x2222 });
    const before = board.time.base.now();
    while (board.time.base.now() - before < 3 * std.time.ns_per_ms) {
        board.time.base.advance(1000);
    }
    send(&board, &.{ 0x3333, 0x4444 });
    try std.testing.expect(run.recorder.?.silent >= 4);
    try std.testing.expectEqual(@as(u32, 0x3333), run.recorder.?.samples.items[run.recorder.?.samples.items.len - 2]);
}

test "a prohibited DWL is reported and no file is written" {
    var board = ra8_board.board.Board.init(allocator);
    defer board.deinit();
    var output = try Output.init();
    defer output.deinit();
    var run: Run = .{};
    run.arm(&board, .{ .path = output.path });
    defer run.deinit();
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr(7, 0, false));
    send(&board, &.{0x1111});
    try run.finish(&output.said.writer, std.testing.io);
    try std.testing.expect(std.mem.indexOf(u8, output.said.written(), "prohibited 111b; ") != null);
    try std.testing.expectError(error.FileNotFound, output.file());
}

test "a shape change mid-stream stops the recording and keeps what came before" {
    var board = ra8_board.board.Board.init(allocator);
    defer board.deinit();
    var output = try Output.init();
    defer output.deinit();
    var run: Run = .{};
    run.arm(&board, .{ .path = output.path });
    defer run.deinit();
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr(1, 0, true));
    send(&board, &.{ 0x1111, 0x2222 });
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr(5, 0, true));
    send(&board, &.{ 0x3333, 0x4444 });
    try run.finish(&output.said.writer, std.testing.io);
    try std.testing.expectEqual(Stop.shape_changed, run.stop);
    const bytes = try output.file();
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 44 + 4), bytes.len);
    try std.testing.expect(std.mem.indexOf(u8, output.said.written(), "stopped early: SSICR changed") != null);
}

test "with no path the board is left without a listener and nothing is said" {
    var board = ra8_board.board.Board.init(allocator);
    defer board.deinit();
    var run: Run = .{};
    run.arm(&board, .{});
    defer run.deinit();
    try std.testing.expect(board.audio.channels[0].listeners.isEmpty());
    var said: std.Io.Writer.Allocating = .init(allocator);
    defer said.deinit();
    try run.finish(&said.writer, std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), said.written().len);
}
