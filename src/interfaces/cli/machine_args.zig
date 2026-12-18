//! Machine-selection and core-topology validation for CLI option parsing
//! (RA8EMU-1342), split out of cli.zig so cli.zig stays under the line cap.
//! The run parser records the name `--part` or `--device` gave in its own
//! place on the line, so a flag's value is never mistaken for a machine;
//! the name is resolved here, against whichever catalog the caller holds.
const std = @import("std");

const cli = @import("cli.zig");
const machine_mod = @import("ra8_chip").core.machine;
const ra8_chip = @import("ra8_chip");

/// Refuse `--cpu1` when the selected machine has no second core.
pub fn checkCores(options: cli.Options) !void {
    if (options.cpu1_path != null and !options.resolvedMachine().hasSecond()) {
        return error.AbsentCore;
    }
}

/// Parse `argv` against a caller-supplied machine catalog (`--part` / `--device`).
pub fn parseWithCatalog(
    argv: []const []const u8,
    machines: []const *const machine_mod.Machine,
) !cli.Options {
    var options = try cli.parseFlags(argv);
    try resolve(&options, machines);
    return options;
}

/// Turn the recorded machine name into its machine, refusing a name the
/// catalog does not hold, then check the core topology the line asks for.
pub fn resolve(options: *cli.Options, machines: []const *const machine_mod.Machine) !void {
    if (options.part_name) |name| {
        const chosen = machine_mod.catalog.findIn(machines, name) orelse return error.UnknownPart;
        options.machine = chosen;
        options.part = chosen.part;
        options.part_set = true;
    }
    try checkCores(options.*);
}

const single_core: machine_mod.Machine = .{
    .name = "single-m33",
    .label = "SINGLE-M33",
    .cores = .{
        .primary = machine_mod.core.cortexM33(.{
            .security = false,
            .fpu = .single,
            .systicks = 1,
        }),
    },
    .part = .ra8d2,
};

test "machine_args resolves custom machine and refuses --cpu1 on single-core" {
    const list = [_]*const machine_mod.Machine{ &machine_mod.catalog.ra8d2, &single_core };
    const ok = try cli.parseWithCatalog(&.{ "emu", "a.elf", "--device", "single-m33" }, &list);
    try std.testing.expectEqual(&single_core, ok.resolvedMachine());
    try std.testing.expect(ok.part_set);
    try std.testing.expectError(
        error.MissingValue,
        cli.parseWithCatalog(&.{ "emu", "a.elf", "--part" }, &list),
    );
    try std.testing.expectError(
        error.AbsentCore,
        cli.parseWithCatalog(&.{ "emu", "a.elf", "--device", "single-m33", "--cpu1", "b.elf" }, &list),
    );
}

test "machine_args leaves --part to a preceding flag that takes it as its value" {
    const list = [_]*const machine_mod.Machine{ &machine_mod.catalog.ra8d2, &single_core };
    const until = try cli.parseWithCatalog(&.{ "emu", "a.elf", "--until", "--part" }, &list);
    try std.testing.expectEqualStrings("--part", until.until.?);
    try std.testing.expectEqual(@as(?*const machine_mod.Machine, null), until.machine);
    try std.testing.expect(!until.part_set);
    const watch = try cli.parseWithCatalog(
        &.{ "emu", "a.elf", "--watch", "--device", "--part", "single-m33" },
        &list,
    );
    try std.testing.expectEqualStrings("--device", watch.watch_place.?);
    try std.testing.expectEqual(&single_core, watch.resolvedMachine());
    try std.testing.expectError(
        error.UnknownPart,
        cli.parseWithCatalog(&.{ "emu", "a.elf", "--part", "ra8p1" }, &list),
    );
    const ctl_line = &.{ "emu", "ctl", "cpu-load", "a.elf", "--part", "single-m33" };
    const ctl = try cli.parseWithCatalog(ctl_line, &list);
    try std.testing.expectEqual(&single_core, ctl.resolvedMachine());
}
