//! CLI configuration and flag parser for `ra8_emulator cluster` (RA8EMU-1456).
const std = @import("std");

const impairment = @import("ra8_session").lab.impairment;
const sci = @import("ra8_chip").periph.sci;

pub const max_nodes: usize = 16;
pub const max_links: usize = 16;

pub const NodeSpec = struct {
    name: []const u8,
    elf_path: []const u8,
    part: ?[]const u8 = null,
    board_profile_path: ?[]const u8 = null,
    cpu1_elf_path: ?[]const u8 = null,
    /// Optional in-memory ELF/profile overrides for embedded callers and tests.
    elf_bytes: ?[]const u8 = null,
    cpu1_elf_bytes: ?[]const u8 = null,
    board_profile_bytes: ?[]const u8 = null,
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
    /// Optional SCI channel override (`null` uses the board's console channel).
    channel_a: ?usize = null,
    channel_b: ?usize = null,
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

const Flag = enum {
    node,
    part,
    board,
    cpu1,
    link,
    impair,
    pcap,
    vcd,
    sr,
    wav,
    duration_ms,
    quantum_us,
    sr_rate,
    audio_rate,
};

const flag_map = std.StaticStringMap(Flag).initComptime(.{
    .{ "--node", .node },
    .{ "--part", .part },
    .{ "--board", .board },
    .{ "--board-profile", .board },
    .{ "--cpu1", .cpu1 },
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
        .part => try applyNodeOption(cfg, .part, val),
        .board => try applyNodeOption(cfg, .board, val),
        .cpu1 => try applyNodeOption(cfg, .cpu1, val),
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

const NodeOptionKind = enum { part, board, cpu1 };

/// Apply `--part`, `--board`, or `--cpu1` either as `NAME=VALUE` for a named node
/// or as a plain `VALUE` targeting the most recently declared `--node`.
fn applyNodeOption(cfg: *Config, kind: NodeOptionKind, raw: []const u8) !void {
    if (cfg.node_count == 0) return error.NodeFlagBeforeNode;
    var target: *NodeSpec = &cfg.nodes[cfg.node_count - 1];
    var value = raw;
    if (std.mem.indexOfScalar(u8, raw, '=')) |eq| {
        if (eq == 0 or eq + 1 >= raw.len) return error.InvalidNodeSpec;
        target = findNodeMut(cfg, raw[0..eq]) orelse return error.UnknownNode;
        value = raw[eq + 1 ..];
    }
    if (value.len == 0) return error.InvalidNodeSpec;
    switch (kind) {
        .part => target.part = value,
        .board => target.board_profile_path = value,
        .cpu1 => target.cpu1_elf_path = value,
    }
}

fn findNodeMut(cfg: *Config, name: []const u8) ?*NodeSpec {
    for (cfg.nodes[0..cfg.node_count]) |*node| {
        if (std.mem.eql(u8, node.name, name)) return node;
    }
    return null;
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
    const name = spec[0..eq];
    if (findNodeMut(cfg, name) != null) return error.DuplicateNodeName;
    cfg.nodes[cfg.node_count] = .{ .name = name, .elf_path = spec[eq + 1 ..] };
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

const UartEndpoint = struct {
    node: []const u8,
    channel: ?usize = null,
};

fn parseUartEndpoint(raw: []const u8) !UartEndpoint {
    if (raw.len == 0) return error.InvalidLinkSpec;
    const dot = std.mem.indexOfScalar(u8, raw, '.') orelse return .{ .node = raw };
    if (dot == 0 or dot + 1 >= raw.len) return error.InvalidLinkSpec;
    const ch = std.fmt.parseInt(usize, raw[dot + 1 ..], 10) catch return error.InvalidLinkSpec;
    if (ch >= sci.channels) return error.InvalidLinkSpec;
    return .{ .node = raw[0..dot], .channel = ch };
}

fn parseUartLink(rest: []const u8) !LinkSpec {
    var it = std.mem.splitScalar(u8, rest, ':');
    const ep_a = try parseUartEndpoint(it.next() orelse return error.InvalidLinkSpec);
    const ep_b = try parseUartEndpoint(it.next() orelse return error.InvalidLinkSpec);
    const baud: u32 = if (it.next()) |rate_str|
        try parseNonZeroU32(rate_str, error.InvalidLinkSpec)
    else
        115_200;
    if (it.next() != null) return error.InvalidLinkSpec;
    return .{
        .kind = .uart_cross,
        .node_a = ep_a.node,
        .node_b = ep_b.node,
        .channel_a = ep_a.channel,
        .channel_b = ep_b.channel,
        .baud_rate = baud,
    };
}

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

test "cluster config parses per-node --part, --board, --cpu1 (sequential and named) and uart channels" {
    const argv = [_][]const u8{
        "--node",  "a=fw_a.elf",
        "--part",  "ra8d2",
        "--board", "ek_ra8d2.board",
        "--cpu1",  "cpu1_a.elf",
        "--node",  "b=fw_b.elf",
        "--part",  "b=ra8p1",
        "--board", "b=custom.board",
        "--cpu1",  "b=cpu1_b.elf",
        "--link",  "uart:a.3:b.4:460800",
    };
    const cfg = try parse(&argv);
    try std.testing.expectEqualStrings("ra8d2", cfg.nodes[0].part.?);
    try std.testing.expectEqualStrings("ek_ra8d2.board", cfg.nodes[0].board_profile_path.?);
    try std.testing.expectEqualStrings("cpu1_a.elf", cfg.nodes[0].cpu1_elf_path.?);
    try std.testing.expectEqualStrings("ra8p1", cfg.nodes[1].part.?);
    try std.testing.expectEqualStrings("custom.board", cfg.nodes[1].board_profile_path.?);
    try std.testing.expectEqualStrings("cpu1_b.elf", cfg.nodes[1].cpu1_elf_path.?);
    try std.testing.expectEqual(@as(?usize, 3), cfg.links[0].channel_a);
    try std.testing.expectEqual(@as(?usize, 4), cfg.links[0].channel_b);
    try std.testing.expectEqual(@as(u32, 460_800), cfg.links[0].baud_rate);
}

test "cluster config rejects single-node, duplicate nodes, and node flags before --node" {
    try std.testing.expectError(error.TooFewClusterNodes, parse(&.{ "--node", "only=fw.elf" }));
    try std.testing.expectError(
        error.DuplicateNodeName,
        parse(&.{ "--node", "a=1.elf", "--node", "a=2.elf" }),
    );
    try std.testing.expectError(
        error.NodeFlagBeforeNode,
        parse(&.{ "--part", "ra8d2", "--node", "a=1.elf", "--node", "b=2.elf" }),
    );
    try std.testing.expectError(
        error.UnknownNode,
        parse(&.{ "--node", "a=1.elf", "--node", "b=2.elf", "--part", "ghost=ra8d2" }),
    );
}
