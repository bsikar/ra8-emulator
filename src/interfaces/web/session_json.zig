//! Structured JSON serialization for `ra8.web` status, `ControlDescriptor`
//! schema (with live `current_arg`), LED1..3 bezel state, telemetry, faults,
//! strict ELF validation, and virtual FAT32 microSD file listings
//! (RA8EMU-1607, RA8EMU-1731, RA8EMU-1733, RA8EMU-1740, RA8EMU-1751).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const cp = @import("ra8_board").custom_part;
const elf_mod = @import("ra8_board").image.elf;
const fat_writer = @import("ra8_components").sd_card.fat_writer;
const gpio_tap = @import("gpio_tap.zig");
const http = @import("http.zig");
const machine_memory = @import("ra8_chip").core.machine.memory;

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_elf_name_len: usize = 128;

pub const ControlValueLookup = struct {
    ctx: *const anyopaque,
    getFn: *const fn (ctx: *const anyopaque, cmd: []const u8) ?[]const u8,
};

pub const StatusSnapshot = struct {
    board_name: []const u8,
    board_label: []const u8,
    paused: bool,
    boot_generation: u64,
    sim_time_ns: u64,
    refresh_count: u64,
    panel: http.PanelDims,
    frontlight_cool: u16,
    frontlight_warm: u16,
    frontlight_enabled: bool,
    audio_seq: u64,
    audio_snap: cp.AudioSnapshot,
    serial_seq: u64 = 0,
    history_count: u32 = 0,
    history_capacity: u32 = 0,
    history_cursor: u32 = 0,
    cpu0_loaded: bool,
    cpu0_name: []const u8,
    cpu0_size: usize,
    cpu0_is_fallback: bool,
    cpu1_loaded: bool,
    cpu1_name: []const u8,
    cpu1_size: usize,
    sd_present: bool,
    sd_mounted: bool,
    sd_capacity_bytes: u64,
    sd_summary: fat_writer.SdSummary,
    max_sd_upload_bytes: u64,
    sd_disk_backed: bool,
    controls: []const cp.ControlDescriptor,
    control_values: ?ControlValueLookup = null,
    board_for_leds: ?*const Board = null,
    telemetry: *const cp.TelemetrySink,
    faults: *const cp.FaultSink,
};

/// Validates ELF header, program-header table bounds, all `PT_LOAD` segment
/// bounds (`p_filesz <= p_memsz`, `p_offset + p_filesz <= bytes.len`), and
/// optional vector-table presence (`RA8EMU-1751`).
pub fn validateElfBytes(bytes: []const u8) error{ ElfTooLarge, InvalidElfMagic, InvalidElfImage }!void {
    return validateElfBytesFor(bytes, null);
}

pub fn validateElfBytesFor(
    bytes: []const u8,
    map_opt: ?*const machine_memory.MemoryMap,
) error{ ElfTooLarge, InvalidElfMagic, InvalidElfImage }!void {
    if (bytes.len > max_elf_bytes) return error.ElfTooLarge;
    if (bytes.len < @sizeOf(elf_mod.Header) or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) {
        return error.InvalidElfMagic;
    }
    const img = elf_mod.Image.init(bytes) catch return error.InvalidElfImage;
    try validateLoadSegments(bytes, img.header());
    if (map_opt) |map| {
        if (img.vectorBaseFor(map) == null) return error.InvalidElfImage;
    }
}

fn validateLoadSegments(bytes: []const u8, head: *align(1) const elf_mod.Header) error{InvalidElfImage}!void {
    if (head.e_phnum == 0 or head.e_phentsize < @sizeOf(elf_mod.ProgramHeader)) {
        return error.InvalidElfImage;
    }
    const ph_table_bytes = std.math.mul(u64, head.e_phnum, head.e_phentsize) catch return error.InvalidElfImage;
    const ph_end = std.math.add(u64, head.e_phoff, ph_table_bytes) catch return error.InvalidElfImage;
    if (ph_end > bytes.len) return error.InvalidElfImage;

    var loadable: usize = 0;
    for (0..head.e_phnum) |idx| {
        const start: usize = @intCast(@as(u64, head.e_phoff) + @as(u64, idx) * @as(u64, head.e_phentsize));
        const ph: *align(1) const elf_mod.ProgramHeader = std.mem.bytesAsValue(
            elf_mod.ProgramHeader,
            bytes[start..][0..@sizeOf(elf_mod.ProgramHeader)],
        );
        if (try validateOneSegment(bytes.len, ph)) loadable += 1;
    }
    if (loadable == 0) return error.InvalidElfImage;
}

fn validateOneSegment(total_len: usize, ph: *align(1) const elf_mod.ProgramHeader) error{InvalidElfImage}!bool {
    if (ph.p_type != elf_mod.pt_load) return false;
    if (ph.p_filesz > ph.p_memsz) return error.InvalidElfImage;
    const seg_end = std.math.add(u64, ph.p_offset, ph.p_filesz) catch return error.InvalidElfImage;
    if (seg_end > total_len) return error.InvalidElfImage;
    return ph.p_filesz > 0;
}

pub fn readBoundedFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.IsDir;
    if (stat.size > max_bytes) return error.ElfTooLarge;
    const len: usize = @intCast(stat.size);
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    var rbuf: [4096]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    try reader.interface.readSliceAll(buf);
    return buf;
}

pub fn writeJsonEscaped(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

fn writeJsonField(writer: *std.Io.Writer, prefix: []const u8, val: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(prefix);
    try writeJsonEscaped(writer, val);
}

pub fn writeStatusJson(snap: StatusSnapshot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeJsonField(writer, "{\"board\":", snap.board_name);
    try writeJsonField(writer, ",\"label\":", snap.board_label);
    try writer.print(",\"paused\":{},\"boot_generation\":{d},\"sim_time_ns\":{d},\"refresh_count\":{d}", .{
        snap.paused, snap.boot_generation, snap.sim_time_ns, snap.refresh_count,
    });
    try writer.print(",\"serial_seq\":{d},\"history\":{{\"count\":{d},\"capacity\":{d},\"cursor\":{d}}}", .{
        snap.serial_seq, snap.history_count, snap.history_capacity, snap.history_cursor,
    });
    try writer.print(",\"panel\":{{\"width\":{d},\"height\":{d},\"format\":", .{
        snap.panel.width, snap.panel.height,
    });
    try writeJsonEscaped(writer, snap.panel.format);
    try writer.print("}},\"frontlight\":{{\"cool_permille\":{d},\"warm_permille\":{d},\"enabled\":{}}}", .{
        snap.frontlight_cool, snap.frontlight_warm, snap.frontlight_enabled,
    });
    try writeAudioAndElfsJson(snap, writer);
    try writer.print(
        ",\"sd\":{{\"present\":{},\"mounted\":{},\"capacity_bytes\":{d},\"file_count\":{d}," ++
            "\"total_bytes\":{d},\"max_upload_bytes\":{d},\"disk_backed\":{}}}",
        .{
            snap.sd_present,
            snap.sd_mounted,
            snap.sd_capacity_bytes,
            snap.sd_summary.file_count,
            snap.sd_summary.total_bytes,
            snap.max_sd_upload_bytes,
            snap.sd_disk_backed,
        },
    );
    try writer.writeAll(",\"leds\":");
    if (snap.board_for_leds) |brd| {
        try gpio_tap.writeLedsJson(brd, writer);
    } else {
        try writer.writeAll("[]");
    }
    try writeControlsJsonWithValues(snap.controls, snap.control_values, writer);
    try writeTelemetryAndFaultsJson(snap.telemetry, snap.faults, writer);
}

fn writeAudioAndElfsJson(snap: StatusSnapshot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print(
        ",\"audio_seq\":{d},\"audio\":{{\"seq\":{d},\"sample_rate_hz\":{d},\"muted\":{},\"volume_half_db\":{d}",
        .{
            snap.audio_seq,
            snap.audio_seq,
            snap.audio_snap.sample_rate_hz,
            snap.audio_snap.muted,
            snap.audio_snap.volume_half_db,
        },
    );
    try writeJsonField(writer, ",\"route\":", snap.audio_snap.route);
    try writeJsonField(writer, ",\"amp_mode\":", snap.audio_snap.amp_mode);
    try writer.print("}},\"elfs\":{{\"cpu0\":{{\"loaded\":{},\"name\":", .{snap.cpu0_loaded});
    try writeJsonEscaped(writer, snap.cpu0_name);
    try writer.print(",\"size\":{d},\"fallback\":{}}},\"cpu1\":{{\"loaded\":{},\"name\":", .{
        snap.cpu0_size, snap.cpu0_is_fallback, snap.cpu1_loaded,
    });
    try writeJsonEscaped(writer, snap.cpu1_name);
    try writer.print(",\"size\":{d}}}}}", .{snap.cpu1_size});
}

pub fn writeControlsJson(controls: []const cp.ControlDescriptor, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return writeControlsJsonWithValues(controls, null, writer);
}

pub fn writeControlsJsonWithValues(
    controls: []const cp.ControlDescriptor,
    lookup: ?ControlValueLookup,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll(",\"controls\":[");
    for (controls, 0..) |ctl, idx| {
        if (idx > 0) try writer.writeByte(',');
        const cur_arg = if (lookup) |lk| lk.getFn(lk.ctx, ctl.cmd) orelse ctl.default_arg else ctl.default_arg;
        try writeJsonField(writer, "{\"cmd\":", ctl.cmd);
        try writeJsonField(writer, ",\"label\":", ctl.label);
        try writeJsonField(writer, ",\"kind\":", @tagName(ctl.kind));
        try writeJsonField(writer, ",\"group\":", ctl.group);
        try writeJsonField(writer, ",\"default_arg\":", ctl.default_arg);
        try writeJsonField(writer, ",\"current_arg\":", cur_arg);
        try writer.print(",\"min\":{d},\"max\":{d},\"step\":{d}", .{ ctl.min, ctl.max, ctl.step });
        try writeJsonField(writer, ",\"unit\":", ctl.unit);
        try writer.writeAll(",\"options\":[");
        for (ctl.options, 0..) |opt, oidx| {
            if (oidx > 0) try writer.writeByte(',');
            try writeJsonEscaped(writer, opt);
        }
        try writer.writeAll("]}");
    }
    try writer.writeByte(']');
}

pub fn writeTelemetryAndFaultsJson(
    telemetry: *const cp.TelemetrySink,
    faults: *const cp.FaultSink,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll(",\"telemetry\":[");
    for (telemetry.items(), 0..) |entry, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeJsonField(writer, "{\"subsystem\":", entry.subsystem);
        try writeJsonField(writer, ",\"key\":", entry.key);
        try writer.writeAll(",\"value\":");
        switch (entry.value) {
            .int => |v| try writer.print("{d}", .{v}),
            .uint => |v| try writer.print("{d}", .{v}),
            .milli => |v| try writer.print("{d}", .{v}),
            .boolean => |v| try writer.print("{}", .{v}),
            .text => |v| try writeJsonEscaped(writer, v),
        }
        try writeJsonField(writer, ",\"unit\":", entry.unit);
        try writer.writeByte('}');
    }
    try writer.print("],\"telemetry_dropped\":{d},\"faults\":[", .{telemetry.dropped});
    for (faults.items(), 0..) |f, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeJsonField(writer, "{\"code\":", f.code);
        try writeJsonField(writer, ",\"subsystem\":", f.subsystem);
        try writeJsonField(writer, ",\"severity\":", @tagName(f.severity));
        try writeJsonField(writer, ",\"message\":", f.message);
        try writer.print(",\"timestamp_ns\":{d}}}", .{f.timestamp_ns});
    }
    try writer.print("],\"has_critical_fault\":{}}}", .{faults.hasCritical()});
}

pub fn writeStoreFilesJson(
    allocator: std.mem.Allocator,
    store: fat_writer.SectorStore,
    present: bool,
    mounted: bool,
    capacity_bytes: u64,
    writer: *std.Io.Writer,
) !void {
    try writer.print(
        "{{\"present\":{},\"mounted\":{},\"capacity_bytes\":{d},\"files\":[",
        .{ present, mounted, capacity_bytes },
    );
    if (present) {
        var items = fat_writer.listStoreFiles(allocator, store) catch std.ArrayList(fat_writer.SdListItem).empty;
        defer fat_writer.freeSdList(allocator, &items);
        for (items.items, 0..) |it, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writeJsonField(writer, "{\"path\":", it.path);
            try writer.print(",\"size\":{d},\"is_dir\":{}}}", .{ it.size, it.is_dir });
        }
    }
    try writer.writeAll("]}");
}

test "writeStatusJson serializes ControlDescriptor current_arg and validateElfBytes rejects truncated segments" {
    const gpa = std.testing.allocator;
    const controls = [_]cp.ControlDescriptor{
        .{ .cmd = "sw1", .label = "SW1", .kind = .button, .group = "Switches" },
        .{ .cmd = "pd.contract", .label = "USB-PD", .kind = .select, .default_arg = "5v", .options = &.{ "0v", "5v", "20v" } },
    };
    var tel: cp.TelemetrySink = .{};
    tel.emit(.{ .subsystem = "gpio", .key = "sw1", .value = .{ .boolean = true } });
    var faults: cp.FaultSink = .{};

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeStatusJson(.{
        .board_name = "ra8d2",
        .board_label = "EK-RA8D2",
        .paused = false,
        .boot_generation = 1,
        .sim_time_ns = 1000,
        .refresh_count = 3,
        .panel = .{ .width = 480, .height = 272, .format = "rgb565" },
        .frontlight_cool = 0,
        .frontlight_warm = 0,
        .frontlight_enabled = false,
        .audio_seq = 0,
        .audio_snap = .{},
        .cpu0_loaded = true,
        .cpu0_name = "app.elf",
        .cpu0_size = 1024,
        .cpu0_is_fallback = false,
        .cpu1_loaded = false,
        .cpu1_name = "",
        .cpu1_size = 0,
        .sd_present = true,
        .sd_mounted = true,
        .sd_capacity_bytes = 64 * 1024 * 1024,
        .sd_summary = .{},
        .max_sd_upload_bytes = 32 * 1024 * 1024,
        .sd_disk_backed = false,
        .controls = &controls,
        .telemetry = &tel,
        .faults = &faults,
    }, &out.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const ctls = parsed.value.object.get("controls").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), ctls.len);
    try std.testing.expectEqualStrings("5v", ctls[1].object.get("current_arg").?.string);

    // Truncated PT_LOAD segment must fail upfront validation (RA8EMU-1751)
    var bad: [128]u8 = @splat(0);
    @memcpy(bad[0..4], "\x7fELF");
    bad[4] = 1;
    bad[5] = 1;
    std.mem.writeInt(u16, bad[18..20], 40, .little);
    std.mem.writeInt(u32, bad[28..32], 52, .little);
    std.mem.writeInt(u16, bad[42..44], 32, .little);
    std.mem.writeInt(u16, bad[44..46], 1, .little);
    std.mem.writeInt(u32, bad[52..56], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, bad[56..60], 96, .little); // p_offset
    std.mem.writeInt(u32, bad[68..72], 512, .little); // p_filesz > bytes.len
    std.mem.writeInt(u32, bad[72..76], 512, .little); // p_memsz
    try std.testing.expectError(error.InvalidElfImage, validateElfBytes(&bad));
}
