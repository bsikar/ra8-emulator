//! The RTOS (`_tx_*` ABI) symbols a `--run-for` soak finds threads through
//! (RA8EMU-619): src/session/run/soak/threads.zig walks them. An image
//! without RTOS symbols names neither, and its soak watches no canaries.
const elf = @import("ra8_board").image.elf;
const soak = @import("run/run.zig").soak;
const symbols = @import("symbols.zig");

pub fn resolve(image: elf.Image, threads: *soak.threads.Threads) void {
    threads.head = symbols.addressOf(image, soak.threads.created_ptr_symbol);
    threads.count_at = symbols.addressOf(image, soak.threads.created_count_symbol);
}
