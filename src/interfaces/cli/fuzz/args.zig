//! Command-line parser and usage documentation for `ra8_emulator fuzz`
//! (RA8EMU-1442, RA8EMU-1443).
const std = @import("std");

const fuzz = @import("ra8_session").fuzz;
const machine_mod = @import("ra8_chip").core.machine;
const part = @import("ra8_chip").core.part;

pub const usage =
    \\usage: ra8_emulator fuzz <firmware.elf> [options]
    \\       ra8_emulator fuzz --smoke [<firmware.elf>] [options]
    \\
    \\Coverage-guided snapshot-reset firmware fuzzer (CoW dirty-page resets +
    \\64 KiB AFL edge bitmap + havoc/splice/dictionary/structure-aware mutator).
    \\
    \\Options:
    \\  --jobs N              parallel worker threads (default: 1, max: 64)
    \\  --corpus DIR          seed corpus directory (loads seeds; saves new coverage)
    \\  --crashes DIR         output directory for deduplicated crashes + .ra8trace
    \\  --dict FILE           AFL-format dictionary file
    \\  --target SPEC         ram:ADDR:MAXLEN[:PREG,LREG] | uart[:CH] |
    \\                        usb[:PIPE|setup] | eth[:pad] | sd[:LBA] | flash[:OFF]
    \\  --trigger PLACE       hex address or ELF symbol for CoW snapshot + injection
    \\  --stop PLACE          hex address or ELF symbol ending an iteration cleanly
    \\  --part NAME           ra8d2 (default), ra8p1, ra8e1, ra4t1, hx6538
    \\  --iterations N        total executions across workers (0 = unlimited)
    \\  --max-instructions N  per-iteration instruction budget (default: 50000)
    \\  --max-input N         maximum mutated input length in bytes (default: 256)
    \\  --seed N              base PRNG seed (default: 0x52413846)
    \\  --structure KIND      raw | len16 | tlv | crlf | usb | eth (default: raw)
    \\  --no-minimize         disable ddmin crash input minimization
    \\  --detect-hang         report instruction-budget exhaustion as Hang crash
    \\  --bkpt-crash          report BKPT (firmware assert) as Breakpoint crash
    \\  --sp-min ADDR         lower stack guard address for StackOverflow oracle
    \\  --full-periph-restore restore full non-memory peripheral snapshot per reset
    \\  --smoke               CI bare-metal smoke mode (deterministic 2000 iters;
    \\                        without ELF runs built-in Cortex-M85 regression target)
    \\  --json                emit final summary as a single JSON object
    \\
    \\Examples:
    \\  ra8_emulator fuzz --smoke
    \\  ra8_emulator fuzz firmware.elf --jobs 4 --corpus ./seeds --crashes ./crashes \
    \\      --target ram:0x22000000:128:r0,r1 --trigger fuzz_entry --stop fuzz_done
    \\  ra8_emulator fuzz firmware.elf --smoke --target uart:8 --iterations 2000
    \\
;

pub const Error = error{
    HelpRequested,
    MissingImage,
    MissingValue,
    BadNumber,
    BadPart,
    BadTarget,
    BadStructure,
    UnknownFlag,
};

pub const Options = struct {
    elf_path: ?[]const u8 = null,
    jobs: usize = 1,
    corpus_dir: ?[]const u8 = null,
    crashes_dir: ?[]const u8 = null,
    dict_path: ?[]const u8 = null,
    target: fuzz.inject.Target = .{ .ram = .{
        .address = fuzz.smoke.target_buf_addr,
        .max_len = 256,
        .ptr_reg = 0,
        .len_reg = 1,
    } },
    target_set: bool = false,
    trigger_place: ?[]const u8 = null,
    stop_place: ?[]const u8 = null,
    device: part.Part = .ra8d2,
    machine: ?*const machine_mod.Machine = null,
    iterations: ?u64 = null,
    max_instructions: ?u64 = null,
    max_input_len: usize = 256,
    seed: u64 = 0x5241_3846,
    structure: fuzz.mutator.StructureHint = .raw,
    minimize_crashes: bool = true,
    detect_hang: bool = false,
    treat_bkpt_as_crash: bool = false,
    sp_min: ?u32 = null,
    full_periph_restore: bool = false,
    smoke: bool = false,
    json: bool = false,

    pub fn resolvedIterations(self: Options) u64 {
        if (self.iterations) |n| return n;
        return if (self.smoke) 2000 else 10_000;
    }

    pub fn resolvedMaxInstructions(self: Options) u64 {
        if (self.max_instructions) |n| return n;
        return if (self.smoke and self.elf_path == null) 200 else 50_000;
    }
};

/// Parse `argv` beginning at index 0 (`ra8_emulator fuzz ...`).
pub fn parse(argv: []const []const u8) Error!Options {
    var opts: Options = .{};
    var idx: usize = 2;
    while (idx < argv.len) : (idx += 1) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return Error.HelpRequested;
        }
        if (try parseBoolFlag(&opts, arg)) continue;
        if (std.mem.startsWith(u8, arg, "--")) {
            try parseValueFlag(&opts, argv, &idx, arg);
            continue;
        }
        if (opts.elf_path != null) return Error.UnknownFlag;
        opts.elf_path = arg;
    }
    if (!opts.smoke and opts.elf_path == null) return Error.MissingImage;
    return opts;
}

fn parseBoolFlag(opts: *Options, arg: []const u8) Error!bool {
    if (std.mem.eql(u8, arg, "--smoke")) {
        opts.smoke = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--json")) {
        opts.json = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-minimize")) {
        opts.minimize_crashes = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--minimize")) {
        opts.minimize_crashes = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--detect-hang")) {
        opts.detect_hang = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--bkpt-crash")) {
        opts.treat_bkpt_as_crash = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--full-periph-restore")) {
        opts.full_periph_restore = true;
        return true;
    }
    return false;
}

fn parseValueFlag(opts: *Options, argv: []const []const u8, idx: *usize, flag: []const u8) Error!void {
    if (idx.* + 1 >= argv.len) return Error.MissingValue;
    idx.* += 1;
    const val = argv[idx.*];
    if (try parsePathFlag(opts, flag, val)) return;
    if (try parseTargetFlag(opts, flag, val)) return;
    if (try parseNumericFlag(opts, flag, val)) return;
    return Error.UnknownFlag;
}

fn parsePathFlag(opts: *Options, flag: []const u8, val: []const u8) Error!bool {
    if (std.mem.eql(u8, flag, "--corpus")) {
        opts.corpus_dir = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--crashes")) {
        opts.crashes_dir = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--dict")) {
        opts.dict_path = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--trigger")) {
        opts.trigger_place = val;
        return true;
    }
    if (std.mem.eql(u8, flag, "--stop")) {
        opts.stop_place = val;
        return true;
    }
    return false;
}

fn parseTargetFlag(opts: *Options, flag: []const u8, val: []const u8) Error!bool {
    if (std.mem.eql(u8, flag, "--target")) {
        opts.target = fuzz.inject.parseTarget(val) catch return Error.BadTarget;
        opts.target_set = true;
        return true;
    }
    if (std.mem.eql(u8, flag, "--part") or std.mem.eql(u8, flag, "--device")) {
        const resolved = resolvePart(val) orelse return Error.BadPart;
        opts.device = resolved.part;
        opts.machine = resolved.machine;
        return true;
    }
    if (std.mem.eql(u8, flag, "--structure")) {
        opts.structure = fuzz.mutator.StructureHint.parse(val) orelse return Error.BadStructure;
        return true;
    }
    return false;
}

fn parseNumericFlag(opts: *Options, flag: []const u8, val: []const u8) Error!bool {
    if (std.mem.eql(u8, flag, "--jobs") or std.mem.eql(u8, flag, "-j")) {
        opts.jobs = try parseBoundedUsize(val, 1, 64, 10);
        return true;
    }
    if (std.mem.eql(u8, flag, "--iterations")) {
        opts.iterations = try parseU64(val);
        return true;
    }
    if (std.mem.eql(u8, flag, "--max-instructions")) {
        opts.max_instructions = try parseU64(val);
        return true;
    }
    if (std.mem.eql(u8, flag, "--max-input")) {
        opts.max_input_len = try parseBoundedUsize(val, 1, 65536, 0);
        return true;
    }
    if (std.mem.eql(u8, flag, "--seed")) {
        opts.seed = try parseU64(val);
        return true;
    }
    if (std.mem.eql(u8, flag, "--sp-min")) {
        opts.sp_min = try parseU32(val);
        return true;
    }
    return false;
}

fn parseBoundedUsize(val: []const u8, min: usize, max: usize, base: u8) Error!usize {
    const n = std.fmt.parseInt(usize, val, base) catch return Error.BadNumber;
    if (n < min or n > max) return Error.BadNumber;
    return n;
}

fn parseU64(val: []const u8) Error!u64 {
    return std.fmt.parseInt(u64, val, 0) catch return Error.BadNumber;
}

fn parseU32(val: []const u8) Error!u32 {
    return std.fmt.parseInt(u32, val, 0) catch return Error.BadNumber;
}

fn resolvePart(name: []const u8) ?struct { part: part.Part, machine: ?*const machine_mod.Machine } {
    if (part.Part.parse(name)) |p| return .{ .part = p, .machine = null };
    if (std.mem.eql(u8, name, "ek-ra8d2")) return .{ .part = .ra8d2, .machine = null };
    for (machine_mod.catalog.all) |m| {
        if (std.mem.eql(u8, m.name, name)) return .{ .part = m.part, .machine = m };
        for (m.aliases) |alias| {
            if (std.mem.eql(u8, alias, name)) return .{ .part = m.part, .machine = m };
        }
    }
    return null;
}

// --- tests ---

test "fuzz args parses multi-core CLI flags and smoke defaults" {
    const opts = try parse(&.{
        "ra8_emulator",  "fuzz",        "fw.elf",
        "--jobs",        "4",           "--corpus",
        "seeds",         "--crashes",   "out",
        "--target",      "uart:8",      "--iterations",
        "5000",          "--structure", "crlf",
        "--detect-hang", "--json",
    });
    try std.testing.expectEqualStrings("fw.elf", opts.elf_path.?);
    try std.testing.expectEqual(@as(usize, 4), opts.jobs);
    try std.testing.expectEqualStrings("seeds", opts.corpus_dir.?);
    try std.testing.expectEqualStrings("out", opts.crashes_dir.?);
    try std.testing.expectEqual(@as(u8, 8), opts.target.uart_rx.channel);
    try std.testing.expectEqual(@as(u64, 5000), opts.resolvedIterations());
    try std.testing.expectEqual(fuzz.mutator.StructureHint.crlf, opts.structure);
    try std.testing.expect(opts.detect_hang and opts.json);

    const smoke_opts = try parse(&.{ "ra8_emulator", "fuzz", "--smoke" });
    try std.testing.expect(smoke_opts.smoke);
    try std.testing.expectEqual(@as(?[]const u8, null), smoke_opts.elf_path);
    try std.testing.expectEqual(@as(u64, 2000), smoke_opts.resolvedIterations());
    try std.testing.expectError(Error.MissingImage, parse(&.{ "ra8_emulator", "fuzz" }));
}
