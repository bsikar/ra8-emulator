//! The snapshot file (RA8EMU-561, RA8EMU-659): a magic, a format version,
//! then sections. Each section is a kind and a length ahead of its bytes,
//! so a later slice (CPU state, peripheral state) adds a kind without
//! breaking a reader that does not know it: an unknown kind is skipped. An
//! unknown version is refused, since its sections may mean something else.
//!
//! Every number is little-endian.
const std = @import("std");

pub const magic = "RA8SNAP\x00".*;
/// Version 3 adds external-memory fabric configuration and timing state.
/// Version 4 moves the Ethernet PHYs and the wire peer out of the ports and
/// the DMA into the rswitch section's own fields (RA8EMU-1042), so a version 3
/// rswitch section would read in the wrong order and is refused.
/// Version 5 adds registry state, private CPU1 memory and image identity.
/// Version 6 saves actual slot counters and the CPU's first/warm-reset state.
/// Earlier layouts lack booted and are refused before decoding guest state.
/// Version 7 saves the configured GLCDC vsync phase and counters.
/// Version 8 requires the typed attachment graph: catalog parts, topology and
/// fault wrappers. A version 7 file has none and is refused before decoding.
/// Version 9 saves the frozen scheduler interval and an open CPU1 turn.
/// Version 10 adds the cut timer's pre-store bank and reload to the grid.
/// Version 9 snapshots cannot restore an in-flight cut without losing time.
/// Version 11 also saves its pre-instruction ENABLE and TICKINT bits.
/// Version 10 cannot restore multiple SysTick stores in one instruction.
/// Version 12 saves an overwritten pre-instruction CVR and its write marker.
/// Version 11 loses that counter when one instruction also stores CVR.
/// Version 13 widens the external fabric to one timed port per bus initiator
/// (DMAC, both DTCs, GLCDC, DRW, CEU and Ethernet) beside the CPUs and the
/// NPU. Version 12 files carry three ports and are refused before decoding.
/// Version 14 saves the PFS/GPIO pad-direction refusal counters. Version 13
/// signals/datapath sections lack those fields and are refused before decode.
pub const version: u32 = 14;

pub const Error = error{ BadMagic, BadVersion, Truncated, DuplicateSection };

/// What a section holds. Values are part of the format and never reused.
pub const Kind = enum(u32) {
    memory = 1,
    /// One core's architectural state (RA8EMU-658).
    cpu = 2,
    /// The virtual time base and its event queue (RA8EMU-661).
    time = 3,
    /// The board's timer units (RA8EMU-662).
    timers = 4,
    /// The board's SCI channels and line buffer (RA8EMU-663).
    serial = 5,
    /// The SPI-mode SD card and the SD host controller's card (RA8EMU-664).
    sd = 6,
    /// The I2C wire: RIIC, the I3C touch line and their parts (RA8EMU-666).
    wire = 7,
    /// The DRW 2D engine (RA8EMU-667).
    raster = 8,
    /// The GLCDC display controller (RA8EMU-668).
    display = 9,
    /// The e-paper panel (RA8EMU-669).
    panel = 10,
    /// The clock generation units and their protection (RA8EMU-670).
    clocks = 11,
    /// Security attribution, MPU, SAU and system control (RA8EMU-671).
    security = 12,
    /// The fixed-size memory controllers (RA8EMU-672).
    controllers = 13,
    /// The option MRAM and the xSPI flash with their sparse contents (RA8EMU-674).
    storage = 14,
    /// The self-contained data path units (RA8EMU-675).
    signals = 15,
    /// The data path units that carry wiring (RA8EMU-676).
    datapath = 16,
    /// The self-contained media and comms units (RA8EMU-678).
    media = 17,
    /// The media and comms units with top-level wiring (RA8EMU-679).
    wired = 18,
    /// The units with wiring in their channel arrays (RA8EMU-681).
    channels = 19,
    /// The board's USB side (RA8EMU-682).
    usb = 20,
    /// The Ethernet switch (RA8EMU-683).
    rswitch = 21,
    /// The NPU (RA8EMU-685).
    npu = 22,
    /// The ESP32-C6 companion (RA8EMU-687).
    c6 = 23,
    /// Which part the board was (RA8EMU-688); a load refuses another part.
    part = 24,
    /// The run's secure and Non-secure SysTick time bases (RA8EMU-694).
    systick = 25,
    /// What the run owed its clocks when it saved (RA8EMU-700).
    stretch = 26,
    registry = 27,
    second_memory = 28,
    second = 29,
    debug_units = 30,
    image = 31,
    board_inputs = 32,
    session_runtime = 33,
    attachments = 34,
    grid = 35,
    /// The external memory fabric's state alone, written in place of the
    /// memory sections by a save that leaves guest memory out.
    fabric = 36,
    ra4t1 = 37,
    _,
};

pub const Section = struct {
    kind: Kind,
    payload: []const u8,
};

pub fn writeHeader(writer: anytype) !void {
    try writer.writeAll(&magic);
    try writer.writeInt(u32, version, .little);
}

/// The section's kind and length; its `len` payload bytes follow.
pub fn writeSectionHeader(writer: anytype, kind: Kind, len: u64) !void {
    try writer.writeInt(u32, @backingInt(kind), .little);
    try writer.writeInt(u64, len, .little);
}

/// Walks the sections of a whole snapshot held in memory.
pub const Reader = struct {
    bytes: []const u8,
    at: usize,

    /// Checks the magic and version.
    pub fn open(bytes: []const u8) Error!Reader {
        if (bytes.len < magic.len) return Error.Truncated;
        if (!std.mem.eql(u8, bytes[0..magic.len], &magic)) return Error.BadMagic;
        var self: Reader = .{ .bytes = bytes, .at = magic.len };
        if (try self.int(u32) != version) return Error.BadVersion;
        return self;
    }

    /// The next section, or null at the end.
    pub fn next(self: *Reader) Error!?Section {
        if (self.at == self.bytes.len) return null;
        const kind: Kind = @fromBackingInt(@intCast(try self.int(u32)));
        const len = try self.int(u64);
        if (len > self.bytes.len - self.at) return Error.Truncated;
        const payload = self.bytes[self.at..][0..@intCast(len)];
        self.at += payload.len;
        return .{ .kind = kind, .payload = payload };
    }

    /// A unique section of `kind`. Scan the tail even after finding it.
    pub fn find(bytes: []const u8, kind: Kind) Error!?Section {
        var reader = try open(bytes);
        var found: ?Section = null;
        while (try reader.next()) |section| {
            if (section.kind == kind) {
                if (found != null) return Error.DuplicateSection;
                found = section;
            }
        }
        return found;
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        const size = @sizeOf(T);
        if (self.bytes.len - self.at < size) return Error.Truncated;
        const value = std.mem.readInt(T, self.bytes[self.at..][0..size], .little);
        self.at += size;
        return value;
    }
};

fn build(list: *std.Io.Writer.Allocating) !void {
    const writer = &list.writer;
    try writeHeader(writer);
    try writeSectionHeader(writer, @fromBackingInt(@intCast(77)), 3);
    try writer.writeAll("abc");
    try writeSectionHeader(writer, .memory, 2);
    try writer.writeAll("xy");
}

test "sections come back in order, and an unknown kind is just skipped" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try build(&list);
    var reader = try Reader.open(list.written());
    const first = (try reader.next()).?;
    try std.testing.expectEqual(@as(u32, 77), @backingInt(first.kind));
    try std.testing.expectEqualStrings("abc", first.payload);
    try std.testing.expectEqualStrings("xy", (try reader.next()).?.payload);
    try std.testing.expect(try reader.next() == null);
    const found = (try Reader.find(list.written(), .memory)).?;
    try std.testing.expectEqualStrings("xy", found.payload);
}

test "a wrong magic or an unknown version is refused" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try build(&list);
    list.written()[0] = 'X';
    try std.testing.expectError(error.BadMagic, Reader.open(list.written()));
    list.written()[0] = magic[0];
    std.mem.writeInt(u32, list.written()[magic.len..][0..4], version + 1, .little);
    try std.testing.expectError(error.BadVersion, Reader.open(list.written()));
    std.mem.writeInt(u32, list.written()[magic.len..][0..4], version - 1, .little);
    try std.testing.expectError(error.BadVersion, Reader.open(list.written()));
}

test "a cut-off file is truncated, not misread" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try build(&list);
    try std.testing.expectError(error.Truncated, Reader.open(list.written()[0..5]));
    var reader = try Reader.open(list.written()[0 .. list.written().len - 1]);
    _ = try reader.next();
    try std.testing.expectError(error.Truncated, reader.next());
}
