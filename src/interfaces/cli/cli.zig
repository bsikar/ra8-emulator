//! The command line: the flags the emulator takes and nothing else.
const std = @import("std");

const args_api = @import("frames/args.zig");
const audio_out = @import("audio_out.zig");
pub const card = @import("card/card.zig");
const chip = @import("ra8_chip");
const cli_diag = @import("cli_diag.zig");
const components = @import("ra8_components");
pub const console_output = @import("console_output.zig");
const coverage_cli = @import("coverage/root.zig");
const cpu_choice = @import("ra8_chip").core.cpu.choice;
pub const ctl = @import("ctl/ctl.zig");
pub const fuzz = @import("fuzz/root.zig");
const glcdc_vsync = @import("ra8_chip").periph.glcdc.vsync;
const gt911 = @import("ra8_components").gt911;
pub const host = @import("host/host.zig");
const host_api = @import("ra8_host");
const machine_args = @import("machine_args.zig");
const max17048 = @import("ra8_components").max17048;
const mem_dump = @import("ra8_session").mem_dump;
const part = @import("ra8_chip").core.part;
const pc_hits = @import("ra8_session").pc_hits;
const ra8_chip = @import("ra8_chip");
const ra8_host = @import("ra8_host");
const request = @import("ra8_components").request;
const rtc_start = @import("ra8_session").rtc.start;
const rtos_load = @import("ra8_session").rtos.load;
const run_flags = @import("run_flags.zig");
const sd_format = @import("ra8_components").sd_card.format;
const state_args = @import("state_args.zig");
pub const usage = @import("usage.zig").text;
const world_flags = @import("world_flags.zig");

/// How many `--dump-sym` names one run will carry.
pub const dump_limit: usize = 8;
/// Default instruction budget when nothing stops the run earlier.
pub const budget: usize = 2_000_000;

/// Ceiling when `--stop-sym` watches a counter.
const watched_budget: usize = 200_000_000;

/// Instructions per modelled millisecond at 1 GHz, bounding `--ms` if SysTick
/// never arms; `budget` extra instructions cover boot.
const instructions_per_ms: usize = 1_000_000;

pub const Options = struct {
    path: []const u8,
    /// Instruction budget asked via `--instructions`.
    instructions: ?usize = null,
    /// Target MCU part (`--part`).
    part: part.Part = .ra8d2,
    part_set: bool = false,
    machine: ?*const chip.core.machine.Machine = null,
    /// The name `--part` or `--device` gave, resolved against a machine
    /// catalog once the whole line is read (machine_args.zig).
    part_name: ?[]const u8 = null,
    history: world_flags.HistoryFlags = .{},
    /// CMSAMON.CMS and SFSAMON.SFS, the Secure code MRAM and SiP flash in
    /// 32 KB units. Null leaves the part unprogrammed.
    cms: ?u9 = null,
    sfs: ?u9 = null,
    /// Format the card on the SPI line before the run. Null leaves it the
    /// way it has always come up: blank, with no volume on it at all.
    sd_new: ?sd_format.Kind = null,
    /// The volume label that format gives the card.
    sd_label: []const u8 = card.setup.default_label,
    /// The card's size in MiB. Null keeps the image's own default.
    sd_size_mb: ?u32 = null,
    /// Raw SDHC image file to attach to the SPI card.
    sd_path: ?[]const u8 = null,
    sd_save: bool = false, // `--sd-save`: write the card back over sd_path at the end
    sdhi: card.setup.Sdhi = .{}, // `--sd-image PATH` [`--sd-writable`]: the SDHI card
    /// A disk in the HS jack's USB stick: "blank" or a raw image path.
    usb_disk: ?[]const u8 = null,
    /// `--usbip PORT`: export the FS device to usbip hosts during the run.
    usbip: ?u16 = null,
    /// `--frame-out PATH`: the panel as a PNG at the end of the run.
    frame_out: ?[]const u8 = null,
    panel_only: bool = false, // `--panel-only`: only the glass, at its own size
    frames: args_api.Options = .{},
    audio: audio_out.Options = .{}, // `--audio-out`, `--audio-rate`
    rtc_start: ?rtc_start.Start = null,
    /// Panel frame clock (`--panel-vsync`).
    panel_vsync: ?glcdc_vsync.Config = null,
    speed: ?u64 = null, // `--speed`/`--realtime`: thousandths of 1x; null runs flat out
    run_for: bool = false, // `--run-for`: a watchdog reset ends the run
    idle_skip: bool = true, // a sleeping core runs to its next edge; `--no-idle-skip` steps it
    usb_loop: bool = false, // cable the HS host jack to the board's own FS device jack
    trace_sd: bool = false, // write one line per SD command to stderr
    state: state_args.Options = .{}, // `--save-state`, `--load-state`
    console: bool = false, // `--console`: stream finished SCI console lines to stdout
    console_reply: chip.periph.sci.reply.Reply = .{},
    dump_sd: ?u32 = null, // print this card block back as hex once the run is over
    faults: ?[]const u8 = null, // `--faults FILE`: hardware changes at virtual times
    /// Contacts queued on the touch panel, one drained per frame read.
    touches: [gt911.queue_depth]gt911.Contact = @splat(gt911.Contact{}),
    touch_count: usize = 0,
    touch_in: ?[]const u8 = null, // `--touch @PATH`: a file or FIFO of host touches, one per line
    input_script: ?[]const u8 = null, // `--input-script PATH`: timed taps, swipes, presses, buttons
    /// What the fuel gauge says is in the battery; the gauge range-checks it.
    battery: max17048.Battery = .{},
    /// Fit the Click module, so the IMU and the fuel gauge answer at all.
    click: bool = false,
    board_profile: ?[]const u8 = null,
    /// `--parts-dir DIR`: declarative hardware parts manifest (`parts.toml` / `manifest.toml`).
    parts_dir: ?[]const u8 = null,
    detach_c6: bool = false,
    /// `--net-record DIR` / `--net-replay DIR`: the C6's host traffic.
    net_tape: ?components.esp_tape.Spec = null,
    /// `--attach NAME@ENDPOINT`: extra catalog models, in the order asked.
    attaches: [request.max]request.Request = undefined,
    attach_count: usize = 0,
    /// A refused access raises the precise BusFault it raises on silicon
    /// instead of ending the run; src/chip/core/cpu/exception/bus_fault.zig. On by default;
    /// `--no-bus-errors` brings back the old end-of-run fault report.
    bus_errors: bool = true,
    /// The Zig core runs from formed blocks; `--no-blocks` steps.
    blocks: bool = true,
    /// Globals to read out of RAM once the run is over, in the order asked.
    dump: [dump_limit][]const u8 = @splat(""),
    dump_count: usize = 0,
    /// A global to watch, and the value that ends the run once it reaches
    /// it. Null watches nothing and the run goes to its instruction budget.
    stop_symbol: ?[]const u8 = null,
    stop_at: u32 = 0,
    /// Console text that ends the run once a finished line contains it
    /// (`--until`), the bench's uart_scrape stop. Null waits for none.
    until: ?[]const u8 = null,
    /// Where to stop, spelled the way `place.parse` reads it: a function,
    /// an address, or either with an offset. Null stops at nothing and the
    /// run goes to its instruction budget.
    break_place: ?[]const u8 = null,
    /// Which arrival at `break_place` ends the run. One is the first.
    break_arrival: u32 = 1,
    /// Print the core registers after the run.
    dump_regs: bool = false,
    /// End the run at the first undefined instruction, before it executes.
    /// Off by default: the sweep reports, it does not decide.
    stop_on_undefined: bool = false,
    /// `--dump-mem` places read after the run, in order.
    dump_mem: [mem_dump.limit]mem_dump.Ask = undefined,
    dump_mem_count: usize = 0,
    /// A place whose stores to record, as the command line spelled it.
    /// Null watches nothing and costs the run nothing.
    watch_place: ?[]const u8 = null,
    /// `--trace-rtos`: record RTOS (`fw_rtos` / `_tx_*` ABI) thread switches. src/session/rtos/hook.zig.
    trace_rtos: bool = false,
    /// `--trace-rtos-out FILE`: also write the trace there.
    trace_rtos_out: ?[]const u8 = null,
    /// `--report json`: the end-of-run report as one JSON line.
    report_json: bool = false,
    /// `--cpu-load`: CPU load per thread and ISR, per core, from the same
    /// hook. src/session/rtos.report.zig.
    cpu_load: bool = false,
    /// `ctl cpu-load`: print just the load object after a one-shot image run.
    ctl_cpu_load: bool = false,
    /// Count instructions and modelled cycles by ELF function.
    profile: bool = false,
    /// Write folded function counts to this path as well as printing them.
    profile_folded: ?[]const u8 = null,
    /// `--profile-thread`: fold only the samples taken while this RTOS
    /// thread (its TCB address, as `--trace-rtos` prints it) was running;
    /// 0 takes those taken while none was.
    profile_thread: ?u32 = null,
    /// `--cpu-load-from` / `--cpu-load-to`: the virtual instructions the
    /// load is charged over. Either one turns `--cpu-load` on.
    cpu_load_window: rtos_load.Window = .{},
    /// `--taken-in`: a function to catch every exception taken inside.
    /// src/session/taken_in.zig says why a tally cannot answer that.
    taken_in_place: ?[]const u8 = null,
    /// `--count-pc`: instruction addresses to count executions of, in the
    /// order they were given. src/session/pc_hits.zig says why a counter
    /// that measures nothing but the execution is worth having.
    count_pc: [pc_hits.limits.places]u32 = @splat(0),
    /// How many of `count_pc` were actually given.
    count_pc_len: usize = 0,
    /// `--chunk`: how many instructions between two boundaries, overriding
    /// the run's own cadence. For asking whether a result depends on where
    /// the boundaries fall. src/chip/core/cadence.zig carries the default.
    chunk_instructions: ?u32 = null,
    /// The second core's image, when the run is a two-core one.
    cpu1_path: ?[]const u8 = null,
    /// `--ns`: the Non-Secure companion image, loaded beside the main one.
    ns_path: ?[]const u8 = null,
    /// `--cpu`: which CPU runs the image; src/chip/core/cpu/choice.zig.
    cpu: cpu_choice.Choice = .zig,
    /// Milliseconds of modelled time the run is allowed, counted in SysTick
    /// periods. Null is untimed and the run goes to its instruction budget.
    ms: ?u64 = null,
    /// `--camera-source KIND[:ARG]`: where the CEU's pixels come from.
    camera: host_api.camera.source_spec.Spec = .{},
    coverage: coverage_cli.Options = .{},
    /// `--rsip-strict`: fault all RSIP-E50D reads/writes instead of running the behavioral model.
    rsip_strict: bool = false,

    /// The names asked for, as a slice rather than the fixed array.
    pub fn dumps(self: *const Options) []const []const u8 {
        return self.dump[0..self.dump_count];
    }

    /// The `--dump-mem` places, in command-line order.
    pub fn memDumps(self: *const Options) []const mem_dump.Ask {
        return self.dump_mem[0..self.dump_mem_count];
    }

    /// Return the requested RTOS window, or null when tracing is disabled.
    pub fn rtosWanted(self: *const Options) ?rtos_load.Window {
        if (!self.trace_rtos and !self.cpu_load) return null;
        return self.cpu_load_window;
    }

    /// Explicit instructions take precedence, then a timed ceiling.
    /// A larger watched budget applies only when a counter was resolved.
    pub fn budgetFor(self: *const Options, watching: bool) usize {
        if (self.instructions) |asked| return asked;
        if (self.ms) |milliseconds| return ceilingFor(milliseconds);
        return if (watching) watched_budget else budget;
    }

    pub fn resolvedMachine(self: Options) *const chip.core.machine.Machine {
        return self.machine orelse chip.core.machine.catalog.ofPart(self.part);
    }
};

fn ceilingFor(milliseconds: u64) usize {
    if (milliseconds == 0) return 0;
    return std.math.cast(usize, milliseconds *| @as(u64, instructions_per_ms) +| @as(u64, budget)) orelse
        std.math.maxInt(usize);
}

pub const parseWithCatalog = machine_args.parseWithCatalog;

pub fn parse(argv: []const []const u8) !Options {
    return machine_args.parseWithCatalog(argv, &chip.core.machine.catalog.all);
}

/// Parse `argv` and record the offending flag/value in `diag` when parsing fails.
pub fn parseDiag(argv: []const []const u8, diag: *cli_diag.Diag) !Options {
    var options = try (if (argv.len >= 2 and std.mem.eql(u8, argv[1], "ctl")) parseCtl(argv) else parseRun(argv, diag));
    machine_args.resolve(&options, &chip.core.machine.catalog.all) catch |err| {
        if (err == error.UnknownPart) diag.* = .{ .flag = "--part", .value = options.part_name };
        return err;
    };
    return options;
}

/// Every flag of `argv`, with any machine name left unresolved.
pub fn parseFlags(argv: []const []const u8) !Options {
    return if (argv.len >= 2 and std.mem.eql(u8, argv[1], "ctl")) parseCtl(argv) else parseRun(argv, null);
}

fn parseRun(argv: []const []const u8, diag: ?*cli_diag.Diag) !Options {
    if (argv.len < 2) return error.MissingImage;
    var options = Options{ .path = "" };
    var path: ?[]const u8 = null;
    var after_dd = false;
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        try stepRunArg(&options, &path, &after_dd, argv, &index, diag);
    }
    options.path = path orelse return error.MissingImage;
    return options;
}

fn stepRunArg(
    options: *Options,
    path: *?[]const u8,
    after_dd: *bool,
    argv: []const []const u8,
    index: *usize,
    diag: ?*cli_diag.Diag,
) !void {
    const arg = argv[index.*];
    if (!after_dd.* and std.mem.eql(u8, arg, "--")) {
        after_dd.* = true;
        return;
    }
    if (!after_dd.* and arg.len > 0 and arg[0] == '-') {
        const start = index.*;
        const matched = parseRunFlag(options, argv, index) catch |err| {
            cli_diag.recordArg(diag, argv, start, index.*);
            return err;
        };
        if (matched) return;
        cli_diag.recordFlag(diag, arg);
        return error.UnknownFlag;
    }
    if (path.* == null) {
        path.* = arg;
        return;
    }
    cli_diag.recordFlag(diag, arg);
    return error.UnknownFlag;
}

fn recordFlag(diag: ?*cli_diag.Diag, arg: []const u8) void {
    if (diag) |d| d.* = .{ .flag = arg };
}

fn parseRunFlag(options: *Options, argv: []const []const u8, index: *usize) !bool {
    if (try world_flags.parse(options, argv, index)) return true;
    if (try parseDebug(options, argv, index)) return true;
    if (try run_flags.parseLimits(options, argv, index)) return true;
    if (try run_flags.parseStops(options, argv, index)) return true;
    return run_flags.parseDumps(options, argv, index);
}

/// Parse one-shot CPU-load command flags.
fn parseCtl(argv: []const []const u8) !Options {
    const args = try ctl.args.parse(argv);
    var options = try parseRun(args.slice(), null);
    options.ctl_cpu_load = true;
    options.cpu_load = true;
    return options;
}

/// Flags that inspect a run rather than shape the board.
fn parseDebug(options: *Options, argv: []const []const u8, index: *usize) !bool {
    if (try args_api.parse(&options.frames, argv, index)) return true;
    if (try state_args.parse(&options.state, argv, index)) return true;
    if (try coverage_cli.parse(&options.coverage, argv, index)) return true;
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--cpu1")) {
        options.cpu1_path = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--ns")) {
        options.ns_path = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--watch")) {
        options.watch_place = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--frame-out")) {
        options.frame_out = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--panel-only")) {
        options.panel_only = true;
    } else if (std.mem.eql(u8, flag, "--trace-rtos")) {
        options.trace_rtos = true;
    } else if (std.mem.eql(u8, flag, "--trace-rtos-out")) {
        options.trace_rtos = true;
        options.trace_rtos_out = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--report")) {
        options.report_json = try reportForm(try world_flags.next(argv, index));
    } else return parseProfileAndCpu(options, argv, index);
    return true;
}

fn parseProfileAndCpu(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--cpu-load")) {
        options.cpu_load = true;
    } else if (std.mem.eql(u8, flag, "--profile")) {
        options.profile = true;
    } else if (std.mem.eql(u8, flag, "--profile-folded")) {
        options.profile = true;
        options.profile_folded = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--profile-thread")) {
        options.profile_thread = try std.fmt.parseInt(u32, try world_flags.next(argv, index), 0);
    } else if (std.mem.eql(u8, flag, "--cpu-load-from")) {
        options.cpu_load = true;
        options.cpu_load_window.from = try std.fmt.parseInt(u64, try world_flags.next(argv, index), 0);
    } else if (std.mem.eql(u8, flag, "--cpu-load-to")) {
        options.cpu_load = true;
        options.cpu_load_window.to = try std.fmt.parseInt(u64, try world_flags.next(argv, index), 0);
    } else return parseCpuAndCounters(options, argv, index);
    return true;
}

fn parseCpuAndCounters(options: *Options, argv: []const []const u8, index: *usize) !bool {
    const flag = argv[index.*];
    if (std.mem.eql(u8, flag, "--taken-in")) {
        options.taken_in_place = try world_flags.next(argv, index);
    } else if (std.mem.eql(u8, flag, "--count-pc")) {
        const at = try std.fmt.parseInt(u32, try world_flags.next(argv, index), 0);
        if (options.count_pc_len >= options.count_pc.len) {
            std.debug.print("--count-pc: a run can count at most {d} addresses\n", .{options.count_pc.len});
            return error.BadValue;
        }
        options.count_pc[options.count_pc_len] = at;
        options.count_pc_len += 1;
    } else if (std.mem.eql(u8, flag, "--chunk")) {
        const width = try std.fmt.parseInt(u32, try world_flags.next(argv, index), 0);
        if (width == 0) return error.BadValue;
        options.chunk_instructions = width;
    } else if (std.mem.eql(u8, flag, "--cpu")) {
        options.cpu = cpu_choice.Choice.parse(try world_flags.next(argv, index)) orelse return error.BadValue;
    } else if (std.mem.eql(u8, flag, "--dump-regs")) {
        options.dump_regs = true;
    } else if (std.mem.eql(u8, flag, "--stop-on-undefined")) {
        options.stop_on_undefined = true;
    } else return false;
    return true;
}

fn reportForm(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "json")) return true;
    if (std.mem.eql(u8, value, "text")) return false;
    return error.BadValue;
}

const Part = ra8_chip.core.part.Part;

test "the command line takes an image and an optional instruction budget" {
    const defaults = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqualStrings("a.elf", defaults.path);
    try std.testing.expectEqual(@as(?usize, null), defaults.instructions);

    const bounded = try parse(&[_][]const u8{ "emu", "a.elf", "--instructions", "64" });
    try std.testing.expectEqual(@as(?usize, 64), bounded.instructions);

    try std.testing.expectError(error.MissingImage, parse(&[_][]const u8{"emu"}));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--instructions" }));
    try std.testing.expectError(error.UnknownFlag, parse(&[_][]const u8{ "emu", "a.elf", "--nope" }));
}

test "CLI usage lists webcam forms on Windows and macOS as well as Linux" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "webcam[:N|PATH] (Linux") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "webcam[:N] (Windows/macOS") != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "--allow-webcam") != null);
}

test "--console streams finished SCI lines when requested" {
    try std.testing.expect(!(try parse(&[_][]const u8{ "emu", "a.elf" })).console);
    try std.testing.expect((try parse(&[_][]const u8{ "emu", "a.elf", "--console" })).console);
}

test "--console-reply takes PROMPT=LINE and refuses an empty prompt" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--console-reply", "READY v1=RA8NET1:61:" });
    try std.testing.expectEqualStrings("READY v1", options.console_reply.prompt);
    try std.testing.expectEqualStrings("RA8NET1:61:", options.console_reply.text);
    try std.testing.expect(!(try parse(&[_][]const u8{ "emu", "a.elf" })).console_reply.armed());
    try std.testing.expectError(error.BadReply, parse(&[_][]const u8{ "emu", "a.elf", "--console-reply", "=x" }));
}

test "the part defaults to the RA8D2 and is named, never guessed" {
    const defaults = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqual(Part.ra8d2, defaults.part);

    const npu_part = try parse(&[_][]const u8{ "emu", "a.elf", "--part", "ra8p1" });
    try std.testing.expectEqual(Part.ra8p1, npu_part.part);

    try std.testing.expectError(error.UnknownPart, parse(&[_][]const u8{ "emu", "a.elf", "--part", "ra8m1" }));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--part" }));
}

test "an unwatched run gets the default budget" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqual(budget, options.budgetFor(false));
}

test "a watched run gets the larger budget, because it stops on its counter" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--stop-sym", "g_tick", "5" });
    try std.testing.expectEqual(watched_budget, options.budgetFor(true));
    try std.testing.expect(watched_budget > budget);
}

test "a timed run's ceiling leaves the default budget for boot" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--ms", "1000" });
    try std.testing.expectEqual(@as(usize, 1000) * instructions_per_ms + budget, options.budgetFor(false));
    try std.testing.expectEqual(@as(usize, 0), ceilingFor(0));
    try std.testing.expectEqual(std.math.maxInt(usize), ceilingFor(std.math.maxInt(u64)));
}

test "a counter that did not resolve watches nothing, so it keeps the default" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--stop-sym", "g_absent", "5" });
    try std.testing.expectEqual(budget, options.budgetFor(false));
}

test "an asked-for budget wins over either default" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--instructions", "64", "--stop-sym", "g_tick", "5" });
    try std.testing.expectEqual(@as(usize, 64), options.budgetFor(true));
    try std.testing.expectEqual(@as(usize, 64), options.budgetFor(false));
}

test "the Click module is off unless --click fits it" {
    const defaults = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expect(!defaults.click);
    const fitted = try parse(&[_][]const u8{ "emu", "a.elf", "--click" });
    try std.testing.expect(fitted.click);
}

test "--sd selects a raw card image" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--sd", "card.img" });
    try std.testing.expectEqualStrings("card.img", options.sd_path.?);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--sd" }));
}

test "--cpu picks the CPU, defaulting to the Zig core" {
    const Choice = ra8_chip.core.cpu.choice.Choice;
    try std.testing.expectEqual(Choice.zig, (try parse(&[_][]const u8{ "emu", "a.elf" })).cpu);
    try std.testing.expectError(error.BadValue, parse(&[_][]const u8{ "emu", "a.elf", "--cpu", "other" }));
    try std.testing.expectEqual(Choice.zig, (try parse(&[_][]const u8{ "emu", "a.elf", "--cpu", "zig" })).cpu);
    try std.testing.expectError(error.BadValue, parse(&[_][]const u8{ "emu", "a.elf", "--cpu", "arm" }));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--cpu" }));
}

test "--ns names the Non-Secure companion image, and is off by default" {
    try std.testing.expectEqual(@as(?[]const u8, null), (try parse(&[_][]const u8{ "emu", "a.elf" })).ns_path);
    const options = try parse(&[_][]const u8{ "emu", "s.elf", "--ns", "s_ns.elf" });
    try std.testing.expectEqualStrings("s_ns.elf", options.ns_path.?);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "s.elf", "--ns" }));
}

test "--cpu-load-from and --cpu-load-to set the load window and turn --cpu-load on" {
    const plain = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expect(plain.rtosWanted() == null);
    const whole = try parse(&[_][]const u8{ "emu", "a.elf", "--cpu-load" });
    try std.testing.expectEqual(@as(u64, 0), whole.rtosWanted().?.from);
    try std.testing.expectEqual(std.math.maxInt(u64), whole.rtosWanted().?.to);
    const windowed = try parse(&[_][]const u8{ "emu", "a.elf", "--cpu-load-from", "1000", "--cpu-load-to", "0x2000" });
    try std.testing.expect(windowed.cpu_load);
    try std.testing.expectEqual(@as(u64, 1000), windowed.rtosWanted().?.from);
    try std.testing.expectEqual(@as(u64, 0x2000), windowed.rtosWanted().?.to);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--cpu-load-to" }));
}

test "precise BusFaults are on unless --no-bus-errors turns them off" {
    const defaults = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expect(defaults.bus_errors);
    const asked = try parse(&[_][]const u8{ "emu", "a.elf", "--bus-errors" });
    try std.testing.expect(asked.bus_errors);
    const off = try parse(&[_][]const u8{ "emu", "a.elf", "--no-bus-errors" });
    try std.testing.expect(!off.bus_errors);
}

test "the Zig core runs formed blocks unless --no-blocks turns them off" {
    const defaults = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expect(defaults.blocks);
    const asked = try parse(&[_][]const u8{ "emu", "a.elf", "--blocks" });
    try std.testing.expect(asked.blocks);
    const off = try parse(&[_][]const u8{ "emu", "a.elf", "--no-blocks" });
    try std.testing.expect(!off.blocks);
}

test "profile prints counts and folded profile takes an output path" {
    const asked = try parse(&[_][]const u8{ "emu", "a.elf", "--profile" });
    try std.testing.expect(asked.profile);
    try std.testing.expectEqual(@as(?[]const u8, null), asked.profile_folded);
    const folded = try parse(&[_][]const u8{ "emu", "a.elf", "--profile-folded", "out.folded" });
    try std.testing.expect(folded.profile);
    try std.testing.expectEqualStrings("out.folded", folded.profile_folded.?);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--profile-folded" }));
}

test "--usb-loop cables the two USB jacks together when requested" {
    try std.testing.expect(!(try parse(&[_][]const u8{ "emu", "a.elf" })).usb_loop);
    try std.testing.expect((try parse(&[_][]const u8{ "emu", "a.elf", "--usb-loop" })).usb_loop);
}

test "--trace-rtos-out takes a path and turns the trace on" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--trace-rtos-out", "run.trace" });
    try std.testing.expect(options.trace_rtos);
    try std.testing.expectEqualStrings("run.trace", options.trace_rtos_out.?);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--trace-rtos-out" }));
}

test "--report takes text or json and refuses anything else" {
    const plain = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expect(!plain.report_json);
    const as_json = try parse(&[_][]const u8{ "emu", "a.elf", "--report", "json" });
    try std.testing.expect(as_json.report_json);
    const as_text = try parse(&[_][]const u8{ "emu", "a.elf", "--report", "json", "--report", "text" });
    try std.testing.expect(!as_text.report_json);
    try std.testing.expectError(error.BadValue, parse(&[_][]const u8{ "emu", "a.elf", "--report", "yaml" }));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--report" }));
}

test "--sd-save attaches the image and asks for the write-back; --sd does not" {
    const saved = try parse(&.{ "ra8_emulator", "fw.elf", "--sd-save", "card.img" });
    try std.testing.expectEqualStrings("card.img", saved.sd_path.?);
    try std.testing.expect(saved.sd_save);
    const plain = try parse(&.{ "ra8_emulator", "fw.elf", "--sd", "card.img" });
    try std.testing.expect(!plain.sd_save);
    const labelled = try parse(&.{ "ra8_emulator", "fw.elf", "--sd-new", "fat32:BOOK" });
    try std.testing.expectEqualStrings("BOOK", labelled.sd_label);
    const bare = try parse(&.{ "ra8_emulator", "fw.elf", "--sd-new", "fat16" });
    try std.testing.expectEqualStrings("RA8", bare.sd_label);
}

test "--touch @PATH names a live touch source; --touch X,Y still queues" {
    const live = try parse(&.{ "emu", "a.elf", "--touch", "@/tmp/touches", "--touch", "3,4" });
    try std.testing.expectEqualStrings("/tmp/touches", live.touch_in.?);
    try std.testing.expectEqual(@as(usize, 1), live.touch_count);
    try std.testing.expectEqual(@as(u16, 3), live.touches[0].x);
}

test "--cms and --sfs set the code MRAM and SiP flash split, nine bits at most" {
    const unset = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqual(@as(?u9, null), unset.cms);
    try std.testing.expectEqual(@as(?u9, null), unset.sfs);

    const split = try parse(&[_][]const u8{ "emu", "a.elf", "--cms", "2", "--sfs", "0x1FF" });
    try std.testing.expectEqual(@as(?u9, 2), split.cms);
    try std.testing.expectEqual(@as(?u9, 0x1FF), split.sfs);

    try std.testing.expectError(error.BadValue, parse(&[_][]const u8{ "emu", "a.elf", "--cms", "0x200" }));
    try std.testing.expectError(error.BadValue, parse(&[_][]const u8{ "emu", "a.elf", "--sfs", "-1" }));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--cms" }));
}

test "the board-world flags still read the same after moving out of cli.zig" {
    const world = try parse(&[_][]const u8{
        "emu",
        "a.elf",
        "--click",
        "--battery",
        "40",
        "--no-blocks",
        "--usb-loop",
    });
    try std.testing.expect(world.click);
    try std.testing.expectEqual(@as(u8, 40), world.battery.soc_pct);
    try std.testing.expect(!world.blocks);
    try std.testing.expect(world.usb_loop);
}

test "--until takes the console text a run ends on" {
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--until", "decode=96x96 PASS" });
    try std.testing.expectEqualStrings("decode=96x96 PASS", options.until.?);
    const none = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqual(@as(?[]const u8, null), none.until);
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--until" }));
}

test "the console tap hands a finished line to the --until wait" {
    var tap = console_output.Tap{ .wait = .{ .needle = "PASS" } };
    try std.testing.expect(tap.wanted());
    try console_output.tapLine(&tap, "demo: boot");
    try std.testing.expect(!tap.waiting().?.met());
    try console_output.tapLine(&tap, "demo: PASS");
    try std.testing.expect(tap.waiting().?.met());
    try std.testing.expect(!(console_output.Tap{}).wanted());
}

test "--attach queues catalog models in the order asked" {
    const none = try parse(&[_][]const u8{ "emu", "a.elf" });
    try std.testing.expectEqual(@as(usize, 0), none.attach_count);
    const two = try parse(&[_][]const u8{
        "emu",
        "a.elf",
        "--attach",
        "max17048@i2c:touch@0x37",
        "--attach",
        "lsm6dso@i2c:riic@0x6A",
    });
    try std.testing.expectEqual(@as(usize, 2), two.attach_count);
    try std.testing.expectEqualStrings("max17048", two.attaches[0].name);
    try std.testing.expectEqualStrings("lsm6dso", two.attaches[1].name);
    try std.testing.expectError(error.UnknownModel, parse(&[_][]const u8{
        "emu",
        "a.elf",
        "--attach",
        "nope@i2c:riic@0x40",
    }));
    try std.testing.expectError(error.MissingValue, parse(&[_][]const u8{ "emu", "a.elf", "--attach" }));
}

test "ctl cpu-load selects an image, a load window and the requested CPU" {
    const options = try parse(&.{
        "emu",
        "ctl",
        "cpu-load",
        "blink.elf",
        "--from",
        "0x10",
        "--to",
        "32",
        "--instructions",
        "128",
        "--cpu",
        "zig",
    });
    try std.testing.expectEqualStrings("blink.elf", options.path);
    try std.testing.expect(options.ctl_cpu_load);
    try std.testing.expect(options.cpu_load);
    try std.testing.expectEqual(@as(u64, 16), options.cpu_load_window.from);
    try std.testing.expectEqual(@as(u64, 32), options.cpu_load_window.to);
    try std.testing.expectEqual(@as(?usize, 128), options.instructions);
    try std.testing.expectEqual(ra8_chip.core.cpu.choice.Choice.zig, options.cpu);
}

test "--dump-mem repeats keep every place in order, each with its own count" {
    const one = try parse(&[_][]const u8{ "emu", "a.elf", "--dump-mem", "0x22100034" });
    try std.testing.expectEqual(@as(usize, 1), one.memDumps().len);
    try std.testing.expectEqual(@as(?u32, null), one.memDumps()[0].words);

    const two = try parse(&[_][]const u8{
        "emu",
        "a.elf",
        "--dump-mem",
        "0x22100034",
        "2",
        "--dump-mem",
        "0x22100008",
    });
    const asks = two.memDumps();
    try std.testing.expectEqual(@as(usize, 2), asks.len);
    try std.testing.expectEqualStrings("0x22100034", asks[0].spec);
    try std.testing.expectEqual(@as(?u32, 2), asks[0].words);
    try std.testing.expectEqualStrings("0x22100008", asks[1].spec);
    try std.testing.expectEqual(@as(?u32, null), asks[1].words);
    try std.testing.expectEqual(@as(usize, 0), (try parse(&[_][]const u8{ "emu", "a.elf" })).memDumps().len);
}

test "--camera-source picks the CEU's source; unknown kinds are refused" {
    const plain = try parse(&.{ "ra8", "app.elf" });
    try std.testing.expectEqual(ra8_host.camera.source_spec.Kind.gradient, plain.camera.kind);
    const chosen = try parse(&.{ "ra8", "app.elf", "--camera-source", "gradient" });
    try std.testing.expectEqual(ra8_host.camera.source_spec.Kind.gradient, chosen.camera.kind);
    try std.testing.expectError(error.UnknownCameraSource, parse(&.{
        "ra8",
        "app.elf",
        "--camera-source",
        "camera:0",
    }));
    const cam = try parse(&.{ "ra8", "app.elf", "--allow-webcam", "--camera-source", "webcam:2" });
    try std.testing.expectEqual(ra8_host.camera.source_spec.Kind.webcam, cam.camera.kind);
    try std.testing.expect(cam.camera.allow_webcam);
    try std.testing.expect(!(try parse(&.{ "ra8", "app.elf", "--camera-source", "webcam" })).camera.allow_webcam);
    try std.testing.expectError(error.MissingValue, parse(&.{ "ra8", "app.elf", "--camera-source" }));
    const still = try parse(&.{ "ra8", "app.elf", "--camera-source", "image:pic.ppm" });
    try std.testing.expectEqual(ra8_host.camera.source_spec.Kind.image, still.camera.kind);
    try std.testing.expectEqualStrings("pic.ppm", still.camera.arg);
    try std.testing.expectError(error.BadValue, parse(&.{ "ra8", "app.elf", "--camera-source", "image" }));
}

test "a timed run gets its window after boot headroom" {
    try std.testing.expectEqual(@as(usize, 0), ceilingFor(0));
    const options = try parse(&[_][]const u8{ "emu", "a.elf", "--ms", "1" });
    try std.testing.expectEqual(budget + instructions_per_ms, options.budgetFor(false));
    try std.testing.expectEqual(std.math.maxInt(usize), ceilingFor(std.math.maxInt(u64)));
}

test "--rsip-strict enables RSIP strict fault mode" {
    try std.testing.expect(!(try parse(&.{ "emu", "a.elf" })).rsip_strict);
    try std.testing.expect((try parse(&.{ "emu", "a.elf", "--rsip-strict" })).rsip_strict);
}

test "--parts-dir records a hardware parts directory path" {
    const plain = try parse(&.{ "emu", "a.elf" });
    try std.testing.expectEqual(@as(?[]const u8, null), plain.parts_dir);
    const with_dir = try parse(&.{ "emu", "a.elf", "--parts-dir", "parts" });
    try std.testing.expectEqualStrings("parts", with_dir.parts_dir.?);
    try std.testing.expectError(error.MissingValue, parse(&.{ "emu", "a.elf", "--parts-dir" }));
}

test "CLI accepts flags before the ELF path, supports --, and rejects leading unknown flags (RA8EMU-1722, RA8EMU-1723)" {
    const before = try parse(&.{ "emu", "--part", "ra8d2", "--instructions", "128", "app.elf" });
    try std.testing.expectEqualStrings("app.elf", before.path);
    try std.testing.expectEqual(Part.ra8d2, before.part);
    try std.testing.expectEqual(@as(?usize, 128), before.instructions);

    const dashed = try parse(&.{ "emu", "--instructions", "64", "--", "-weird.elf" });
    try std.testing.expectEqualStrings("-weird.elf", dashed.path);
    try std.testing.expectEqual(@as(?usize, 64), dashed.instructions);

    var diag: cli_diag.Diag = .{};
    try std.testing.expectError(error.UnknownFlag, parseDiag(&.{ "emu", "--help" }, &diag));
    try std.testing.expectEqualStrings("--help", diag.flag.?);

    diag = .{};
    try std.testing.expectError(error.BadValue, parseDiag(&.{ "emu", "a.elf", "--report", "yaml" }, &diag));
    try std.testing.expectEqualStrings("--report", diag.flag.?);
    try std.testing.expectEqualStrings("yaml", diag.value.?);
}

test {
    _ = args_api;
    _ = audio_out;
    _ = card;
    _ = machine_args;
    _ = state_args;
}
