//! Fit the CLI's SD card options onto the board's card.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const disk_card = @import("ra8_components").sd_card.disk_card;
const disk_file = @import("ra8_host").disk_file;
const sd_advice = @import("ra8_components").sd_card.format_advice;
const sd_format = @import("ra8_components").sd_card.format;
const sd_image = @import("ra8_components").sd_card.image;
const sparse_disk = @import("ra8_host").sparse_disk;

/// The label a `--sd-new` format gives the card when the spec names none.
pub const default_label = "RA8";

/// Hard ceiling for `--sd` raw image imports to prevent unbounded OOM reads.
pub const max_sd_image_bytes: usize = 256 * 1024 * 1024;

/// The format and label a `--sd-new FS[:LABEL]` spec asks for.
pub fn newSpec(spec: []const u8) !struct { sd_format.Kind, []const u8 } {
    const split = std.mem.indexOfScalar(u8, spec, ':') orelse spec.len;
    const kind = sd_format.Kind.parse(spec[0..split]) orelse return error.UnknownFormat;
    return .{ kind, if (split < spec.len) spec[split + 1 ..] else default_label };
}

pub const prepareSdhi = @import("ra8_rpc").served_card.prepare;

/// `--sd-image PATH` backs the SDHI card with a raw host image; the card's
/// RAM store is the overlay, written back over PATH only with `--sd-writable`.
pub const Sdhi = @import("ra8_rpc").served_card.Options;

/// Sparse positional-I/O SDHI card attachment for `--sd-image [--sd-writable]`.
/// Keeps multi-GB images off RAM; RO writes stay in `DiskCard.overlay`,
/// writable runs write directly via `pwrite` and sync on `deinit`.
pub const MountedDisk = struct {
    card: ?*disk_card.DiskCard = null,

    pub fn active(self: *const MountedDisk) bool {
        return self.card != null;
    }

    pub fn attach(
        self: *MountedDisk,
        allocator: std.mem.Allocator,
        io: std.Io,
        board: *Board,
        sdhi: Sdhi,
    ) !void {
        if (sdhi.dir != null or sdhi.app_count > 0) return;
        const path = sdhi.image orelse return;
        const backing_file = sparse_disk.PositionalDisk.open(allocator, io, path, sdhi.writable) catch |err| {
            std.debug.print("cannot read SD image {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        const dc = disk_card.DiskCard.init(
            allocator,
            disk_card.backingFrom(sparse_disk.PositionalDisk, backing_file),
            sdhi.writable,
        ) catch |err| {
            backing_file.close();
            std.debug.print("--sd-image {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        self.deinit();
        self.card = dc;
        board.card[0].card = dc.line();
    }

    pub fn deinit(self: *MountedDisk) void {
        if (self.card) |dc| {
            dc.deinit();
            self.card = null;
        }
    }
};

/// Whether `sdhi` uses a direct sparse disk file (`--sd-image` without `--sd-dir`/`--app`).
pub fn usesSparseDisk(sdhi: Sdhi) bool {
    return sdhi.image != null and sdhi.dir == null and sdhi.app_count == 0;
}

/// Write the SDHI card back over its image when `--sd-writable` asked.
pub fn saveSdhi(board: *Board, io: std.Io, sdhi: Sdhi) void {
    if (!sdhi.writable) return;
    const path = sdhi.image orelse return;
    disk_file.replace(io, std.Io.Dir.cwd(), path, &board.host_card) catch |err| {
        std.debug.print("--sd-image {s}: not saved: {s}\n", .{ path, @errorName(err) });
    };
}

/// Write the card back over its `--sd-save` image when the run ends. A
/// failed write is reported and leaves the image file as it was.
pub fn saveBack(board: *const Board, io: std.Io, sd_path: ?[]const u8, save: bool) void {
    if (!save) return;
    const path = sd_path orelse return;
    disk_file.replace(io, std.Io.Dir.cwd(), path, &board.sd.img) catch |err| {
        std.debug.print("SD image {s}: not saved: {s}\n", .{ path, @errorName(err) });
    };
}

/// Size and format the card, or import a raw host image when requested.
pub fn prepare(
    board: *Board,
    io: std.Io,
    trace_sd: bool,
    sd_path: ?[]const u8,
    sd_size_mb: ?u32,
    sd_new: ?sd_format.Kind,
    sd_label: []const u8,
) !void {
    board.sd.trace = trace_sd;
    if (sd_path) |path| {
        if (sd_new != null or sd_size_mb != null) return error.ConflictingCardOptions;
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            std.heap.page_allocator,
            .limited(max_sd_image_bytes),
        ) catch |err| {
            std.debug.print("cannot read SD image {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        defer std.heap.page_allocator.free(bytes);
        board.sd.img.loadBytes(bytes) catch |err| {
            std.debug.print("SD image {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        return;
    }
    if (sd_size_mb) |megabytes| {
        const blocks = std.math.mul(u32, megabytes, 1024 * 1024 / sd_image.geometry.block_bytes) catch {
            std.debug.print("--sd-size {d}: not a card size this model can state exactly\n", .{megabytes});
            return error.BadCardSize;
        };
        if (!board.sd.img.resize(blocks)) {
            std.debug.print("--sd-size {d}: not a card size this model can state exactly\n", .{megabytes});
            return error.BadCardSize;
        }
    }
    const kind = sd_new orelse return;
    board.sd_volume = sd_format.apply(&board.sd.img, kind, sd_label) catch |err| {
        std.debug.print("--sd-new {s}: {s}\n", .{ kind.text(), @errorName(err) });
        sd_advice.printRemedy(kind, err);
        return err;
    };
}

test "prepare rejects overflowing --sd-size instead of silently saturating" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try std.testing.expectError(
        error.BadCardSize,
        prepare(&board, std.testing.io, false, null, std.math.maxInt(u32), null, default_label),
    );
}
