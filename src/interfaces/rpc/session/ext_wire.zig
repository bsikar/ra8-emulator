//! Wire codecs, `mcp_meta` descriptors, and typed view unpackers for canonical
//! RPC superpower routes `0x01D0..0x01D8` (RFC 0001 section 4.2, RA8EMU-1506).
const std = @import("std");

const proto = @import("rpc.zig");

pub const max_blob: usize = proto.max_payload - 256;
pub const max_entries_blob: usize = 65_536;
pub const max_text_blob: usize = 65_536;
pub const max_console_blob: usize = 32_768;

// 0x01D0: read_registers_batch
pub const RegistersBatchAsk = struct {
    core: proto.Core = .cpu0,
    pub const mcp_meta = .{
        .description = "Read all core, FPU, MVE, and security/fault registers atomically",
        .fields = .{ .core = .{ .description = "Target core (cpu0 or cpu1)" } },
    };
};

pub const RegistersBatchReply = struct {
    core: proto.Core,
    state_epoch: u64,
    r_bytes: []const u8,
    sp: u32,
    lr: u32,
    pc: u32,
    xpsr: u32,
    msp: u32,
    psp: u32,
    msplim: u32,
    psplim: u32,
    primask: u32,
    basepri: u32,
    faultmask: u32,
    control: u32,
    fpscr: u32,
    vpr: u32,
    has_fpu: u8,
    has_mve: u8,
    s_bytes: []const u8,
    cfsr: u32,
    hfsr: u32,
    dfsr: u32,
    mmfar: u32,
    bfar: u32,
    afsr: u32,
    sfsr: u32,
    sfar: u32,
    control_ns: u32,
    msp_ns: u32,
    psp_ns: u32,
    pub const max_len = .{ .r_bytes = 52, .s_bytes = 128 };

    pub fn gpr(self: RegistersBatchReply, idx: usize) u32 {
        if (idx >= 13 or (idx + 1) * 4 > self.r_bytes.len) return 0;
        return std.mem.readInt(u32, self.r_bytes[idx * 4 ..][0..4], .little);
    }

    pub fn fpuReg(self: RegistersBatchReply, idx: usize) u32 {
        if (idx >= 32 or (idx + 1) * 4 > self.s_bytes.len) return 0;
        return std.mem.readInt(u32, self.s_bytes[idx * 4 ..][0..4], .little);
    }
};

// 0x01D1: list_points
pub const PointKind = enum(u8) { breakpoint = 0, watchpoint = 1, deferred_breakpoint = 2 };

pub const ListPointsAsk = struct {
    core: proto.Core = .cpu0,
    pub const mcp_meta = .{
        .description = "List all active breakpoints, deferred named breakpoints, and watchpoints",
        .fields = .{ .core = .{ .description = "Target core (cpu0 or cpu1)" } },
    };
};

pub const ListPointsReply = struct {
    core: proto.Core,
    breakpoint_count: u16,
    watchpoint_count: u16,
    deferred_count: u16,
    entries: []const u8,
    pub const max_len = .{ .entries = max_entries_blob };
};

pub const PointRow = struct {
    kind: PointKind,
    id: u32,
    address: u32,
    length: u32,
    access: u8,
    enabled: u8,
    hits: u32,
    name: []const u8,
};

pub const PointsView = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(self: *PointsView) ?PointRow {
        if (self.at + 21 > self.bytes.len) return null;
        const b = self.bytes[self.at..];
        const kind: PointKind = std.enums.fromInt(PointKind, b[0]) orelse return null;
        const id = std.mem.readInt(u32, b[1..5], .little);
        const address = std.mem.readInt(u32, b[5..9], .little);
        const length = std.mem.readInt(u32, b[9..13], .little);
        const access = b[13];
        const enabled = b[14];
        const hits = std.mem.readInt(u32, b[15..19], .little);
        const name_len = std.mem.readInt(u16, b[19..21], .little);
        if (self.at + 21 + name_len > self.bytes.len) return null;
        const name = self.bytes[self.at + 21 ..][0..name_len];
        self.at += 21 + name_len;
        return .{
            .kind = kind,
            .id = id,
            .address = address,
            .length = length,
            .access = access,
            .enabled = enabled,
            .hits = hits,
            .name = name,
        };
    }
};

pub fn appendPointRow(w: *std.Io.Writer, row: PointRow) !void {
    try w.writeByte(@backingInt(row.kind));
    try w.writeInt(u32, row.id, .little);
    try w.writeInt(u32, row.address, .little);
    try w.writeInt(u32, row.length, .little);
    try w.writeByte(row.access);
    try w.writeByte(row.enabled);
    try w.writeInt(u32, row.hits, .little);
    const nlen: u16 = @intCast(@min(row.name.len, 255));
    try w.writeInt(u16, nlen, .little);
    try w.writeAll(row.name[0..nlen]);
}

// 0x01D2: display_snapshot
pub const DisplayFormat = enum(u8) { png = 0, rgba8888 = 1 };

pub const DisplaySnapshotAsk = struct {
    format: DisplayFormat = .png,
    pub const mcp_meta = .{
        .description = "Pull current LCD or e-ink framebuffer in PNG or RGBA8888 format",
        .fields = .{ .format = .{ .description = "Output image encoding (png or rgba8888)" } },
    };
};

pub const DisplaySnapshotReply = struct {
    format: DisplayFormat,
    width: u32,
    height: u32,
    frame_seq: u64,
    virtual_ns: u64,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_blob };
};

// 0x01D3: decomp_function
pub const DecompFunctionAsk = struct {
    core: proto.Core = .cpu0,
    address: u32 = 0,
    use_pc: u8 = 0,
    max_lines: u16 = 256,
    symbol: []const u8 = "",
    pub const max_len = .{ .symbol = 256 };
    pub const mcp_meta = .{
        .description = "Reconstruct static CFG, dataflow, and annotated pseudocode for a function",
        .fields = .{
            .core = .{ .description = "Target core" },
            .address = .{ .description = "Target code address", .format = .hex_or_u32 },
            .use_pc = .{ .description = "1 to decompile function containing current PC" },
            .max_lines = .{ .description = "Maximum emitted pseudocode lines (capped at 512)" },
            .symbol = .{ .description = "Optional symbol name (overrides address when non-empty)" },
        },
    };
};

pub const DecompFunctionReply = struct {
    core: proto.Core,
    entry: u32,
    block_count: u16,
    line_count: u16,
    truncated: u8,
    name: []const u8,
    signature: []const u8,
    text: []const u8,
    pub const max_len = .{ .name = 256, .signature = 512, .text = max_text_blob };
};

// 0x01D4: rtos_snapshot
pub const RtosSnapshotAsk = struct {
    core: proto.Core = .cpu0,
    max_threads: u16 = 64,
    max_modules: u16 = 32,
    pub const mcp_meta = .{
        .description = "Snapshot ThreadX threads (state, priority, stack HWM) and loaded TXM modules",
        .fields = .{
            .core = .{ .description = "Target core" },
            .max_threads = .{ .description = "Maximum threads to include" },
            .max_modules = .{ .description = "Maximum loaded TXM modules to include" },
        },
    };
};

pub const RtosSnapshotReply = struct {
    core: proto.Core,
    rtos_detected: u8,
    current_thread: u32,
    thread_count: u16,
    module_count: u16,
    payload: []const u8,
    pub const max_len = .{ .payload = max_entries_blob };
};

// 0x01D5: fault_report
pub const FaultReportAsk = struct {
    core: proto.Core = .cpu0,
    pub const mcp_meta = .{
        .description = "Structured hardware-truth fault report (SCB, MPU, SAU, ECC, WDT, POEG, frame)",
        .fields = .{ .core = .{ .description = "Target core" } },
    };
};

pub const FaultReportReply = struct {
    core: proto.Core,
    cfsr: u32,
    hfsr: u32,
    dfsr: u32,
    mmfar: u32,
    bfar: u32,
    afsr: u32,
    sfsr: u32,
    sfar: u32,
    mpu_faults: u32,
    mpu_addr: u32,
    mpu_region: i16,
    sau_domain: u8,
    ecc_single: u32,
    ecc_double: u32,
    wdt_underflows: u32,
    iwdt_underflows: u32,
    poeg_trips: u32,
    bus_raised: u32,
    bus_escalated: u32,
    stacked_valid: u8,
    stacked_bytes: []const u8,
    summary: []const u8,
    pub const max_len = .{ .stacked_bytes = 32, .summary = 4096 };

    pub fn stackedWord(self: FaultReportReply, idx: usize) u32 {
        if (idx >= 8 or (idx + 1) * 4 > self.stacked_bytes.len) return 0;
        return std.mem.readInt(u32, self.stacked_bytes[idx * 4 ..][0..4], .little);
    }
};

// 0x01D6: symbols_query
pub const SymbolsQueryAsk = struct {
    core: proto.Core = .cpu0,
    query: []const u8 = "",
    address: u32 = 0,
    by_address: u8 = 0,
    max_results: u16 = 64,
    pub const max_len = .{ .query = 256 };
    pub const mcp_meta = .{
        .description = "Query ELF and loaded module symbols by prefix, substring, or address",
        .fields = .{
            .core = .{ .description = "Target core" },
            .query = .{ .description = "Case-insensitive prefix or substring filter" },
            .address = .{ .description = "Address to look up when by_address=1", .format = .hex_or_u32 },
            .by_address = .{ .description = "1 to resolve covering symbol at address" },
            .max_results = .{ .description = "Maximum symbols returned (capped at 256)" },
        },
    };
};

pub const SymbolsQueryReply = struct {
    core: proto.Core,
    total_matched: u32,
    returned: u16,
    entries: []const u8,
    pub const max_len = .{ .entries = max_entries_blob };
};

pub const SymbolRow = struct {
    address: u32,
    size: u32,
    kind: u8,
    name: []const u8,
};

pub const SymbolsView = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(self: *SymbolsView) ?SymbolRow {
        if (self.at + 11 > self.bytes.len) return null;
        const b = self.bytes[self.at..];
        const address = std.mem.readInt(u32, b[0..4], .little);
        const size = std.mem.readInt(u32, b[4..8], .little);
        const kind = b[8];
        const nlen = std.mem.readInt(u16, b[9..11], .little);
        if (self.at + 11 + nlen > self.bytes.len) return null;
        const name = self.bytes[self.at + 11 ..][0..nlen];
        self.at += 11 + nlen;
        return .{ .address = address, .size = size, .kind = kind, .name = name };
    }
};

pub fn appendSymbolRow(w: *std.Io.Writer, row: SymbolRow) !void {
    try w.writeInt(u32, row.address, .little);
    try w.writeInt(u32, row.size, .little);
    try w.writeByte(row.kind);
    const nlen: u16 = @intCast(@min(row.name.len, 255));
    try w.writeInt(u16, nlen, .little);
    try w.writeAll(row.name[0..nlen]);
}

// 0x01D7: memory_search
pub const MemorySearchAsk = struct {
    core: proto.Core = .cpu0,
    start: u32,
    length: u32,
    pattern: []const u8,
    max_hits: u16 = 64,
    pub const max_len = .{ .pattern = 256 };
    pub const mcp_meta = .{
        .description = "Search guest memory range for an exact byte pattern server-side",
        .fields = .{
            .core = .{ .description = "Target core" },
            .start = .{ .description = "Start address", .format = .hex_or_u32 },
            .length = .{ .description = "Byte length to scan (capped at 4 MiB)" },
            .pattern = .{ .description = "Non-empty byte pattern (up to 256 bytes)" },
            .max_hits = .{ .description = "Maximum match addresses to return (capped at 256)" },
        },
    };
};

pub const MemorySearchReply = struct {
    core: proto.Core,
    scanned_bytes: u32,
    hit_count: u16,
    truncated: u8,
    hits: []const u8,
    pub const max_len = .{ .hits = 256 * 4 };
};

pub const MemoryHitsView = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(self: *MemoryHitsView) ?u32 {
        if (self.at + 4 > self.bytes.len) return null;
        const val = std.mem.readInt(u32, self.bytes[self.at..][0..4], .little);
        self.at += 4;
        return val;
    }
};

// 0x01D8: uart_tail
pub const channel_itm: u8 = 0xFE;
pub const channel_all: u8 = 0xFF;

pub const UartTailAsk = struct {
    channel: u8 = channel_all,
    since_seq: u64 = 0,
    max_bytes: u32 = 16_384,
    pub const mcp_meta = .{
        .description = "Cursor-based read of buffered UART/SCI/ITM console output",
        .fields = .{
            .channel = .{ .description = "SCI channel 0..9, 254 for ITM, 255 for all channels" },
            .since_seq = .{ .description = "Monotonic sequence cursor from prior call (0 from start)" },
            .max_bytes = .{ .description = "Maximum bytes returned (capped at 32 KiB)" },
        },
    };
};

pub const UartTailReply = struct {
    channel: u8,
    next_seq: u64,
    dropped: u64,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_console_blob };
};

test "ext_wire PointsView and SymbolsView round-trip packed entries" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try appendPointRow(&w, .{
        .kind = .breakpoint,
        .id = 7,
        .address = 0x0200_0100,
        .length = 2,
        .access = 0,
        .enabled = 1,
        .hits = 3,
        .name = "main",
    });
    var pv: PointsView = .{ .bytes = w.buffered() };
    const row = pv.next().?;
    try std.testing.expectEqual(PointKind.breakpoint, row.kind);
    try std.testing.expectEqual(@as(u32, 7), row.id);
    try std.testing.expectEqualStrings("main", row.name);
    try std.testing.expect(pv.next() == null);

    var sbuf: [256]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&sbuf);
    try appendSymbolRow(&sw, .{ .address = 0x0200_0400, .size = 64, .kind = 2, .name = "Reset_Handler" });
    var sv: SymbolsView = .{ .bytes = sw.buffered() };
    const sym = sv.next().?;
    try std.testing.expectEqual(@as(u32, 0x0200_0400), sym.address);
    try std.testing.expectEqualStrings("Reset_Handler", sym.name);
    try std.testing.expect(sv.next() == null);

    var wire_buf: [512]u8 = undefined;
    const enc = try proto.encode(UartTailAsk, .{ .channel = 0, .since_seq = 42, .max_bytes = 512 }, &wire_buf);
    const dec = try proto.decode(UartTailAsk, enc);
    try std.testing.expectEqual(@as(u64, 42), dec.since_seq);
}
