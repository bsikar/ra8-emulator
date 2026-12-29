const elf = @import("ra8_board").image.elf;
const rtos_tcb = @import("rtos/tcb.zig");
const soak = @import("run/run.zig").soak;
const symbols = @import("symbols.zig");

pub fn resolve(image: elf.Image, threads: *soak.threads.Threads) void {
    threads.head = symbols.addressOf(image, soak.threads.created_ptr_symbol);
    threads.count_at = symbols.addressOf(image, soak.threads.created_count_symbol);
    const layout = rtos_tcb.fromImage(image);
    threads.stack_start_offset = layout.stack_start;
    threads.created_next_offset = layout.created_next;
}
