//! CLI configuration and flag parser for `ra8_emulator cluster` (RA8EMU-1456).
const std = @import("std");

const impairment = @import("ra8_session").lab.impairment;

pub const max_nodes: usize = 16;
pub const max_links: usize = 16;

pub const NodeSpec = struct {
    name: []const u8,
    elf_path: []const u8,
};

pub const LinkKind = enum {
    eth_switch,
    canfd,
    ble,
    uart_cross,
};

pub const LinkSpec = struct {
    kind: LinkKind,
    node_a: []const u8 = "",
    node_b: []const u8 = "",
    baud_rate: u32 = 115_200,
};

pub const Config = struct {
    nodes: [max_nodes]NodeSpec = undefined,
    node_count: usize = 0,
    links: [max_links]LinkSpec = undefined,
    link_count: usize = 0,
    impairment_profile: impairment.Profile = .{},
    pcap_target: ?[]const u8 = null,
    vcd_path: ?[]const u8 = null,
    sigrok_path: ?[]const u8 = null,
    wav_path: ?[]const u8 = null,
    duration_ms: u64 = 100,
    quantum_us: u64 = 10,
    sigrok_rate_hz: u64 = 1_000_000,
    audio_rate_hz: u32 = 48_000,

    pub fn nodeSlice(self: *const Config) []const NodeSpec {
        return self.nodes[0..self.node_count];
    }

    pub fn linkSlice(self: *const Config) []const LinkSpec {
        return self.links[0..self.link_count];
    }
};

const Flag = enum { node, link, impair, pcap, vcd, sr, wav, duration_ms, quantum_us, sr_rate, audio_rate };

const flag_map = std.StaticStringMap(Flag).initComptime(.{
    .{ "--node", .node },
    .{ "--link", .link },
    .{ "--impair", .impair },
    .{ "--pcap", .pcap },
    .{ "--vcd", .vcd },
    .{ "--sr", .sr },
    .{ "--wav", .wav },
    .{ "--duration-ms", .duration_ms },
    .{ "--quantum-us", .quantum_us },
    .{ "--sr-rate", .sr_rate },
    .{ "--audio-rate", .audio_rate },
});

/// Parse `ra8_emulator cluster` arguments into a validated `Config`.
pub fn parse(argv: []const []const u8) !Config {
    var cfg: Config = .{};
    var idx: usize = 0;
    while (idx < argv.len) : (idx += 1) {
        const flag = flag_map.get(argv[idx]) orelse return error.UnknownClusterFlag;
        try applyFlag(&cfg, flag, try nextVal(argv, &idx));
    }
    if (cfg.node_count < 2) return error.TooFewClusterNodes;
    return cfg;
}

fn applyFlag(cfg: *Config, flag: Flag, val: []const u8) !void {
    switch (flag) {
        .node => try addNode(cfg, val),
        .link => try addLink(cfg, val),
        .impair => cfg.impairment_profile = try impairment.parseSpec(val),
        .pcap => cfg.pcap_target = val,
        .vcd => cfg.vcd_path = val,
        .sr => cfg.sigrok_path = val,
        .wav => cfg.wav_path = val,
        .duration_ms => cfg.duration_ms = try std.fmt.parseInt(u64, val, 10),
        .quantum_us => cfg.quantum_us = try parseNonZeroU64(val, error.InvalidQuantum),
        .sr_rate => cfg.sigrok_rate_hz = try parseNonZeroU64(val, error.InvalidSampleRate),
        .audio_rate => cfg.audio_rate_hz = try parseNonZeroU32(val, error.InvalidAudioRate),
    }
}

fn parseNonZeroU64(val: []const u8, zero_err: anyerror) !u64 {
    const n = try std.fmt.parseInt(u64, val, 10);
    if (n == 0) return zero_err;
    return n;
}

fn parseNonZeroU32(val: []const u8, zero_err: anyerror) !u32 {
    const n = try std.fmt.parseInt(u32, val, 10);
    if (n == 0) return zero_err;
    return n;
}

fn nextVal(argv: []const []const u8, idx: *usize) ![]const u8 {
    if (idx.* + 1 >= argv.len) return error.MissingFlagValue;
    idx.* += 1;
    return argv[idx.*];
}

fn addNode(cfg: *Config, spec: []const u8) !void {
    if (cfg.node_count >= max_nodes) return error.TooManyNodes;
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidNodeSpec;
    if (eq == 0 or eq + 1 >= spec.len) return error.InvalidNodeSpec;
    cfg.nodes[cfg.node_count] = .{ .name = spec[0..eq], .elf_path = spec[eq + 1 ..] };
    cfg.node_count += 1;
}

fn addLink(cfg: *Config, spec: []const u8) !void {
    if (cfg.link_count >= max_links) return error.TooManyLinks;
    if (std.mem.eql(u8, spec, "eth-switch")) {
        cfg.links[cfg.link_count] = .{ .kind = .eth_switch };
    } else if (std.mem.eql(u8, spec, "canfd")) {
        cfg.links[cfg.link_count] = .{ .kind = .canfd };
    } else if (std.mem.eql(u8, spec, "ble")) {
        cfg.links[cfg.link_count] = .{ .kind = .ble };
    } else if (std.mem.startsWith(u8, spec, "uart:")) {
        cfg.links[cfg.link_count] = try parseUartLink(spec[5..]);
    } else {
        return error.InvalidLinkSpec;
    }
    cfg.link_count += 1;
}

fn parseUartLink(rest: []const u8) !LinkSpec {
    var it = std.mem.splitScalar(u8, rest, ':');
    const a = it.next() orelse return error.InvalidLinkSpec;
    const b = it.next() orelse return error.InvalidLinkSpec;
    if (a.len == 0 or b.len == 0) return error.InvalidLinkSpec;
    const baud: u32 = if (it.next()) |rate_str|
        try std.fmt.parseInt(u32, rate_str, 10)
    else
        115_200;
    return .{ .kind = .uart_cross, .node_a = a, .node_b = b, .baud_rate = baud };
}

// --- tests ---

test "cluster config parses 2+ nodes, links, impairment, and capture outputs" {
    const argv = [_][]const u8{
        "--node",        "a=fw_a.elf",
        "--node",        "b=fw_b.elf",
        "--link",        "eth-switch",
        "--link",        "canfd",
        "--link",        "ble",
        "--link",        "uart:a:b:921600",
        "--impair",      "latency_us=100,drop_ppm=5000",
        "--pcap",        "tcp://127.0.0.1:19000",
        "--vcd",         "out.vcd",
        "--sr",          "out.sr",
        "--wav",         "out.wav",
        "--duration-ms", "250",
        "--quantum-us",  "20",
    };
    const cfg = try parse(&argv);
    try std.testing.expectEqual(@as(usize, 2), cfg.node_count);
    try std.testing.expectEqualStrings("a", cfg.nodes[0].name);
    try std.testing.expectEqualStrings("fw_b.elf", cfg.nodes[1].elf_path);
    try std.testing.expectEqual(@as(usize, 4), cfg.link_count);
    try std.testing.expectEqual(@as(u32, 921_600), cfg.links[3].baud_rate);
    try std.testing.expectEqual(@as(u64, 100_000), cfg.impairment_profile.base_latency_ns);
    try std.testing.expectEqualStrings("tcp://127.0.0.1:19000", cfg.pcap_target.?);
    try std.testing.expectEqual(@as(u64, 250), cfg.duration_ms);
    try std.testing.expectEqual(@as(u64, 20), cfg.quantum_us);
}

test "cluster config rejects single-node invocation" {
    const argv = [_][]const u8{ "--node", "only=fw.elf" };
    try std.testing.expectError(error.TooFewClusterNodes, parse(&argv));
}
