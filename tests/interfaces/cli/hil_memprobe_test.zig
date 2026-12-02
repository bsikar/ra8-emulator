const std = @import("std");
const cli_app = @import("cli_app");

const mod = cli_app.hil_memprobe;

test "hil memprobe parseArgs parses flags and handles help" {
    const argv = [_][]const u8{
        "ra8_emulator",
        "hil",
        "memprobe",
        "--board",
        "ek-ra8d2",
        "--serial",
        "001086567198",
        "--elf",
        "blink.elf",
        "--symbol",
        "g_blink_tick",
        "--min-advance",
        "5",
        "--seconds",
        "3",
        "--failure-symbol",
        "g_fail",
        "--max-failure-advance",
        "1",
    };
    const opts = (try mod.parseArgs(&argv)).?;
    try std.testing.expectEqualStrings("ek-ra8d2", opts.board);
    try std.testing.expectEqual(@as(u64, 1086567198), opts.serial);
    try std.testing.expectEqualStrings("blink.elf", opts.elf);
    try std.testing.expectEqualStrings("g_blink_tick", opts.symbol);
    try std.testing.expectEqual(@as(u32, 5), opts.min_advance);
    try std.testing.expectEqual(@as(u32, 3), opts.seconds);
    try std.testing.expectEqualStrings("g_fail", opts.failure_symbol.?);
    try std.testing.expectEqual(@as(u32, 1), opts.max_failure_advance);

    const help_argv = [_][]const u8{ "ra8_emulator", "hil", "memprobe", "--help" };
    try std.testing.expect((try mod.parseArgs(&help_argv)) == null);

    const missing_argv = [_][]const u8{ "ra8_emulator", "hil", "memprobe", "--board", "ek-ra8d2" };
    try std.testing.expectError(error.BadArguments, mod.parseArgs(&missing_argv));
}

test "hil memprobe resolveBoard returns valid specs without changing board_profile" {
    const d2 = try mod.resolveBoard("ek-ra8d2");
    try std.testing.expectEqualStrings("R7KA8D2KF_CPU0", d2.device);
    try std.testing.expectEqual(@as(u32, 0x411F_D231), d2.cpuid);
    try std.testing.expectEqual(@as(usize, 2), d2.option_regions.len);

    const e1 = try mod.resolveBoard("fpb-ra8e1");
    try std.testing.expectEqualStrings("R7FA8E1AF", e1.device);
    try std.testing.expectEqual(@as(u32, 0x410F_D232), e1.cpuid);

    const t1 = try mod.resolveBoard("fpb-ra4t1");
    try std.testing.expectEqualStrings("R7FA4T1BB", t1.device);
    try std.testing.expectEqual(@as(u32, 0x410F_D214), t1.cpuid);
}
