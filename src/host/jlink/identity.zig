//! Parses the identity and halted register lines reported by `ra8_probe` JSON
//! receipts or legacy J-Link Commander output: probe serial, SCB CPUID
//! (0xE000ED00), optional factory part-number readback (`PNR0..3`), PC, and SP.
const std = @import("std");

const emu_list = @import("emu_list.zig");

const cpuid_address: u32 = 0xE000ED00;
const cpuid_line_prefix = std.fmt.comptimePrint("{X:0>8} = ", .{cpuid_address});

pub const Identity = struct {
    serial: u64,
    cpuid: u32,
    part: [16]u8 = @splat(0),
    part_len: u8 = 0,

    pub fn partSlice(self: *const Identity) []const u8 {
        return self.part[0..self.part_len];
    }
};

pub const Registers = struct {
    pc: u32,
    sp: u32,
};

const Ra8ProbeInfoJson = struct {
    status: []const u8 = "",
    cpuid: ?u32 = null,
    pnr: ?[]const u8 = null,
    serial: ?[]const u8 = null,
};

/// Parses a `ra8_probe info --json` receipt into `Identity`, binding the
/// caller-pinned USB `serial` and verifying optional `pnr` readback.
pub fn parseRa8ProbeInfo(text: []const u8, serial: u64, require_part: bool) !Identity {
    const line = extractJsonLine(text) orelse return error.BadIdentity;
    var fba_buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const parsed = std.json.parseFromSlice(
        Ra8ProbeInfoJson,
        fba.allocator(),
        line,
        .{ .ignore_unknown_fields = true },
    ) catch return error.BadIdentity;
    const info = parsed.value;
    if (std.mem.eql(u8, info.status, "FAIL") or std.mem.eql(u8, info.status, "ERROR")) {
        return error.BadIdentity;
    }
    if (info.serial) |raw_serial| {
        const parsed_serial = emu_list.serialOf(raw_serial) catch return error.BadIdentity;
        if (parsed_serial != serial) return error.WrongProbe;
    }
    var out: Identity = .{
        .serial = serial,
        .cpuid = info.cpuid orelse return error.NoCore,
    };
    if (info.pnr) |raw_pnr| {
        const trimmed = std.mem.trimEnd(u8, raw_pnr, " \x00\xff");
        if (trimmed.len > out.part.len) return error.BadIdentity;
        @memcpy(out.part[0..trimmed.len], trimmed);
        out.part_len = @intCast(trimmed.len);
    }
    if (require_part and out.part_len == 0) return error.NoPartNumber;
    return out;
}

fn extractJsonLine(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len >= 2 and line[0] == '{' and line[line.len - 1] == '}') {
            found = line;
        }
    }
    return found;
}

pub fn parse(text: []const u8) !Identity {
    return parseWithPart(text, null);
}

const ScanState = struct {
    serial: ?u64 = null,
    cpuid: ?u32 = null,
    part: [16]u8 = @splat(0),
    part_found: bool = false,
};

fn absorbLine(state: *ScanState, line: []const u8, addr_prefix: []const u8) !void {
    if (try serialLine(line)) |value| {
        if (state.serial != null and state.serial.? != value) return error.BadIdentity;
        state.serial = value;
    } else if (try cpuidLine(line)) |value| {
        state.cpuid = value;
    } else if (addr_prefix.len != 0 and std.mem.startsWith(u8, line, addr_prefix)) {
        state.part = try decodePartWords(line[addr_prefix.len..]);
        state.part_found = true;
    }
}

pub fn parseWithPart(text: []const u8, part_addr: ?u32) !Identity {
    var state: ScanState = .{};
    var addr_prefix_buf: [16]u8 = undefined;
    const addr_prefix = if (part_addr) |addr|
        try std.fmt.bufPrint(&addr_prefix_buf, "{X:0>8} = ", .{addr})
    else
        "";

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        try absorbLine(&state, std.mem.trim(u8, raw, "\r "), addr_prefix);
    }
    var out: Identity = .{
        .serial = state.serial orelse return error.NoProbe,
        .cpuid = state.cpuid orelse return error.NoCore,
    };
    if (part_addr != null) {
        if (!state.part_found) return error.NoPartNumber;
        const trimmed = std.mem.trimEnd(u8, &state.part, " \x00\xff");
        @memcpy(out.part[0..trimmed.len], trimmed);
        out.part_len = @intCast(trimmed.len);
    }
    return out;
}

fn decodePartWords(rest: []const u8) ![16]u8 {
    var out: [16]u8 = @splat(0);
    var tokens = std.mem.tokenizeScalar(u8, rest, ' ');
    var index: usize = 0;
    while (index < 4) : (index += 1) {
        const word_hex = tokens.next() orelse return error.BadIdentity;
        if (word_hex.len != 8) return error.BadIdentity;
        const word = std.fmt.parseInt(u32, word_hex, 16) catch return error.BadIdentity;
        std.mem.writeInt(u32, out[index * 4 ..][0..4], word, .little);
    }
    return out;
}

fn serialLine(line: []const u8) !?u64 {
    if (!std.mem.startsWith(u8, line, "S/N: ")) return null;
    return std.fmt.parseInt(u64, line["S/N: ".len..], 10) catch error.BadIdentity;
}

fn cpuidLine(line: []const u8) !?u32 {
    if (!std.mem.startsWith(u8, line, cpuid_line_prefix)) return null;
    const word = std.mem.trim(u8, line[cpuid_line_prefix.len..], " ");
    if (word.len != 8) return error.BadIdentity;
    return std.fmt.parseInt(u32, word, 16) catch error.BadIdentity;
}

/// Extracts the last halted `PC = XXXXXXXX` and `SP(R13)= XXXXXXXX` lines.
pub fn parseRegisters(text: []const u8) !Registers {
    var pc: ?u32 = null;
    var sp: ?u32 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, "\r ");
        if (hexAfter(line, "PC = ")) |value| pc = value;
        if (hexAfter(line, "SP(R13)= ")) |value| sp = value;
    }
    return .{ .pc = pc orelse return error.BadRegisters, .sp = sp orelse return error.BadRegisters };
}

fn hexAfter(line: []const u8, prefix: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = std.mem.trimStart(u8, line[prefix.len..], " ");
    if (rest.len < 8) return null;
    return std.fmt.parseInt(u32, rest[0..8], 16) catch null;
}

/// Refuses a probe that answered with another serial or a core other than the expected one.
pub fn check(found: Identity, serial: u64, cpuid: u32) !void {
    if (found.serial != serial) return error.WrongProbe;
    if (found.cpuid != cpuid) return error.WrongCore;
}

/// Refuses a probe whose factory part-number readback does not match `expected`.
pub fn checkWithPart(found: Identity, serial: u64, cpuid: u32, expected_part: []const u8) !void {
    try check(found, serial, cpuid);
    if (expected_part.len != 0 and !std.mem.eql(u8, found.partSlice(), expected_part)) {
        return error.WrongPart;
    }
}

const identity = @This();

test "CPUID and serial verification rejects mismatched probe or core" {
    const sample =
        "Firmware: J-Link OB-RA4M2 compiled Feb 20 2025 16:34:52\r\n" ++
        "S/N: 1083322193\r\n" ++
        "Found Cortex-M85 r0p2, Little endian.\r\n" ++
        "E000ED00 = 410FD232 \r\n" ++
        "PC = 02000996, CycleCnt = 00001234\r\n" ++
        "SP(R13)= 22000610, MSP= 22000610, PSP= 00000000, R14(LR) = 02000341\r\n";
    const found = try identity.parse(sample);
    try std.testing.expectEqual(@as(u64, 1083322193), found.serial);
    try std.testing.expectEqual(@as(u32, 0x410FD232), found.cpuid);
    try identity.check(found, 1083322193, 0x410FD232);
    try std.testing.expectError(error.WrongProbe, identity.check(found, 1088957027, 0x410FD232));
    try std.testing.expectError(error.WrongCore, identity.check(found, 1083322193, 0x410FD214));

    const regs = try identity.parseRegisters(sample);
    try std.testing.expectEqual(@as(u32, 0x02000996), regs.pc);
    try std.testing.expectEqual(@as(u32, 0x22000610), regs.sp);
}

test "factory PNR0..3 readback decodes exact Renesas part numbers and rejects part mismatches" {
    const sample_e1 =
        "S/N: 1083322193\r\n" ++
        "E000ED00 = 410FD232 \r\n" ++
        "030080F0 = 41463752 41314538 46434446 20202042 \r\n";
    const found_e1 = try identity.parseWithPart(sample_e1, 0x0300_80F0);
    try std.testing.expectEqualStrings("R7FA8E1AFDCFB", found_e1.partSlice());
    try identity.checkWithPart(found_e1, 1083322193, 0x410FD232, "R7FA8E1AFDCFB");
    try std.testing.expectError(
        error.WrongPart,
        identity.checkWithPart(found_e1, 1083322193, 0x410FD232, "R7FA4T1BB3CFM"),
    );

    const sample_t1 =
        "S/N: 1088957027\r\n" ++
        "E000ED00 = 410FD214 \r\n" ++
        "010080F0 = 41463752 42315434 46433342 2020204D \r\n";
    const found_t1 = try identity.parseWithPart(sample_t1, 0x0100_80F0);
    try std.testing.expectEqualStrings("R7FA4T1BB3CFM", found_t1.partSlice());
    try identity.checkWithPart(found_t1, 1088957027, 0x410FD214, "R7FA4T1BB3CFM");
}

test "ra8_probe info --json parser extracts CPUID and PNR and enforces required part" {
    const sample =
        "{\"status\":\"PASS\",\"target\":\"ra8e1\",\"vtref_mv\":3310,\"dpidr\":1805657207," ++
        "\"cpuid\":1091555890,\"dhcsr\":1,\"lockup\":false,\"halted\":false,\"pnr\":\"R7FA8E1AFDCFB\"}\n";
    const found = try identity.parseRa8ProbeInfo(sample, 1083322193, true);
    try std.testing.expectEqual(@as(u64, 1083322193), found.serial);
    try std.testing.expectEqual(@as(u32, 0x410F_D232), found.cpuid);
    try std.testing.expectEqualStrings("R7FA8E1AFDCFB", found.partSlice());

    const no_pnr =
        "{\"status\":\"PASS\",\"target\":\"ra8d2\",\"cpuid\":1092604465,\"lockup\":false,\"halted\":false}\n";
    const d2 = try identity.parseRa8ProbeInfo(no_pnr, 1086567198, false);
    try std.testing.expectEqual(@as(u32, 0x411F_D231), d2.cpuid);
    try std.testing.expectError(error.NoPartNumber, identity.parseRa8ProbeInfo(no_pnr, 1086567198, true));

    const fail_json = "{\"status\":\"FAIL\",\"cpuid\":1091555890}\n";
    try std.testing.expectError(error.BadIdentity, identity.parseRa8ProbeInfo(fail_json, 1083322193, false));
}
