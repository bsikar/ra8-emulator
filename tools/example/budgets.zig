//! Per-image minimum instruction budgets for the example table.
//! Overrides act as a floor (`max(table_budget, caller_budget)`).
const std = @import("std");

pub const Override = struct {
    image: []const u8,
    instructions: []const u8,
};

/// Images that need more than the default to reach their verdict, and the
/// budget each was seen to finish inside.
pub const overrides = [_]Override{
    .{ .image = "ra8_io_swap_demo.elf", .instructions = "20000000" },
    // The LED-only blinks pass on an LED toggling twice; at 2M
    // each has only switched its LEDs on once, at 10M they read x3.
    .{ .image = "blink_hal.elf", .instructions = "10000000" },
    .{ .image = "blink_ra8p1.elf", .instructions = "10000000" },
    // Thread A toggles LED1 every 500 ThreadX ticks of 1 ms at 1 GHz, so its
    // second edge lands near 500M; at 600M LED1 reads x2 on both backends
    //.
    .{ .image = "threadx_blink.elf", .instructions = "600000000" },
    // CPU1's ThreadX kernel needs 10 SysTick ticks (about 2.5M CPU1 cycles at
    // 250 MHz) before the M85 prints "10 ticks PASS".
    .{ .image = "threadx_cpu1.elf", .instructions = "40000000" },
    // The module on CPU1 has to run ten times, each a tx_thread_sleep(1),
    // before the M85 prints "module ran 10 times PASS".
    .{ .image = "txm_manager_cpu1.elf", .instructions = "60000000" },
    // The fault, the kill and ten manager ticks after it.
    .{ .image = "txm_fault_cpu1.elf", .instructions = "60000000" },
    // The same two module checks with the module manager on the M85 (CPU0):
    // both print PASS by 30M on the Zig core; the budget is double that
    //.
    .{ .image = "txm_manager_m85.elf", .instructions = "60000000" },
    .{ .image = "txm_fault_m85.elf", .instructions = "60000000" },
    .{ .image = "txm_sd_hello_m85.elf", .instructions = "60000000" },
    // Helium Q0-Q7 and VPR across ten kernel/module switches on the M85:
    // PASS by 12M on the Zig core; the budget is 30M.
    .{ .image = "txm_helium_m85.elf", .instructions = "30000000" },
    // Two loads of the same module, ten runs each, with a stop and an unload
    // between them.
    .{ .image = "txm_reload_cpu1.elf", .instructions = "120000000" },
    // A ThreadX module rebases its own data pointers before it runs
    //. txm_table_cpu1 reads its table at 10M, not 5M;
    // txm_rpc_cpu1 answers ten ra8_rpc calls at 30M, not 20M. Each budget is
    // double the first seen to pass on both backends.
    .{ .image = "txm_table_cpu1.elf", .instructions = "20000000" },
    .{ .image = "txm_rpc_cpu1.elf", .instructions = "60000000" },
    // A module on each core with calls over the mailbox, then CPU1's module
    // killed and ten M85 ticks after it. The last line lands
    // by 60M on both backends, not at 40M; the budget is double that.
    .{ .image = "txm_dual_mailbox.elf", .instructions = "120000000" },
    // The SD examples provision, mount and read back a FAT card.
    // Each budget is the first doubling from 5M seen to reach the PASS line on
    // both backends; epub_toc needs 80M on --cpu zig.
    .{ .image = "epub_open.elf", .instructions = "20000000" },
    .{ .image = "epub_toc.elf", .instructions = "80000000" },
    .{ .image = "ra8_io_sd_demo.elf", .instructions = "10000000" },
    .{ .image = "tz_secure_only_sd.elf", .instructions = "20000000" },
    // import_reader streams BOOK.EPB, compiles its EPUB and validates the
    // cached RABOOK1 blob; 20M reaches its PASS banner on both cores.
    .{ .image = "import_reader.elf", .instructions = "20000000" },
    // The Non-Secure ThreadX tick reads 2 at the 2M default and 5 at 5M; 10M
    // clears the probe's floor of 5 with room.
    .{ .image = "tz_threadx_demo.elf", .instructions = "10000000" },
    // RSA/ECC signature checks in software mbedtls bignum code;
    // PASS seen at 200M on both backends, not at 100M.
    .{ .image = "rot_verify_hil.elf", .instructions = "200000000" },
    // Software GCM and bignum KATs; PASS seen at 400M on both
    // backends, not at 200M.
    .{ .image = "psa_crypto_hil.elf", .instructions = "400000000" },
};

pub fn find(image: []const u8) ?Override {
    for (overrides) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return entry;
    }
    return null;
}

/// The budget to run `image` at, given the caller's (null means the
/// emulator's default). A caller budget that does not parse is passed
/// through untouched for the emulator to reject.
pub fn pick(image: []const u8, default: ?[]const u8) ?[]const u8 {
    const own = find(image) orelse return default;
    const given = default orelse return own.instructions;
    const asked = std.fmt.parseInt(u64, given, 0) catch return given;
    const floor = std.fmt.parseInt(u64, own.instructions, 10) catch return given;
    return if (floor > asked) own.instructions else given;
}
