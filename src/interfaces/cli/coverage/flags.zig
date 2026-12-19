//! CLI coverage export flags (`--coverage-lcov`, `--coverage-json`, `--coverage-mcdc`).
const std = @import("std");

const world_flags = @import("../world_flags.zig");

/// End-of-run coverage report output paths requested on the command line.
pub const Options = struct {
    /// `--coverage-lcov PATH`: emit LCOV `.info` tracefile at run end.
    lcov: ?[]const u8 = null,
    /// `--coverage-json PATH`: emit structured JSON coverage report at run end.
    json: ?[]const u8 = null,
    /// `--coverage-mcdc PATH`: emit DO-178C Level B / IEC 61508 SIL 3 MC/DC report JSON at run end.
    mcdc: ?[]const u8 = null,

    /// True when at least one coverage report output was requested.
    pub fn wanted(self: Options) bool {
        return self.lcov != null or self.json != null or self.mcdc != null;
    }
};

/// Parse one coverage CLI flag at `argv[index.*]`, advancing `index` past its value.
pub fn parse(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--coverage-lcov")) {
        options.lcov = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--coverage-json")) {
        options.json = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--coverage-mcdc")) {
        options.mcdc = try world_flags.next(argv, index);
    } else {
        return false;
    }
    return true;
}

// --- tests ---

test "coverage flags parse --coverage-lcov, --coverage-json, and --coverage-mcdc" {
    const argv = [_][]const u8{
        "--coverage-lcov",
        "out/cov.info",
        "--coverage-json",
        "out/cov.json",
        "--coverage-mcdc",
        "out/mcdc.json",
    };
    var opts: Options = .{};
    try std.testing.expect(!opts.wanted());

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        try std.testing.expect(try parse(&opts, &argv, &i));
    }
    try std.testing.expect(opts.wanted());
    try std.testing.expectEqualStrings("out/cov.info", opts.lcov.?);
    try std.testing.expectEqualStrings("out/cov.json", opts.json.?);
    try std.testing.expectEqualStrings("out/mcdc.json", opts.mcdc.?);
}

test "coverage flags reject missing path argument and ignore unknown flags" {
    const missing = [_][]const u8{"--coverage-lcov"};
    var opts: Options = .{};
    var idx: usize = 0;
    try std.testing.expectError(error.MissingValue, parse(&opts, &missing, &idx));

    const other = [_][]const u8{"--instructions"};
    idx = 0;
    try std.testing.expect(!try parse(&opts, &other, &idx));
}
