//! Second core (CPU1) sharing CPU0's board RAM and peripheral bus.
//!
//! CPU1 borrows CPU0's backing store (`Store.init(&cpu0)`) and peripheral bus
//! for shared SRAM and IPC. CPU0 owns virtual time, ticks, and the NVIC; CPU1
//! runs without its own clock or interrupts. CPU1 keeps a private SAU instance
//! so its PPB writes do not overwrite CPU0's map.
//!
//! Not copyable once opened (`open` initializes in place because watch/SAU/MPU
//! hooks take self addresses). Scheduling is round-robin per chunk boundary.

const std = @import("std");

const cadence = @import("../cadence.zig");
const fault = @import("../fault.zig");
const fault_clear = @import("../../periph/fault/clear.zig");
const loaded_image = @import("../loaded_image.zig");
const memmap = @import("../memmap.zig");
const mpu = @import("../../periph/mpu/mpu.zig");
const mpu_guard = @import("../mpu_guard.zig");
const sau = @import("../../periph/sau/sau.zig");
const scb = @import("../../periph/scb/scb.zig");
const second_wait = @import("wait.zig");

const Guest = @import("../cpu/memory/guest/guest.zig").Guest;
const guest_load = @import("../cpu/memory/load.zig");
const Store = @import("../cpu/memory/store.zig").Store;

/// CPU1's turn length against CPU0's round, from the CPU clock dividers.
pub const rate = @import("../rate.zig");

pub const State = @import("state.zig").State;

/// What the board hands CPU1 at bring-up (RA8EMU-1012).
pub const Wiring = @import("wiring.zig").Wiring;

/// VTOR resets to the core's initial vector base (CPU1INITVTOR for CPU1), not
/// to zero. The PPB is per-store RAM here, so the word written lands in this
/// core's System Control Space only and CPU0's VTOR is left as it was.
pub fn primeVectorTable(memory: Guest, base: u32) !void {
    try memory.writeWord(memmap.scb.vtor, base);
}

/// What seeding CPU1's image left behind: bytes written and its table.
pub const Seeded = struct { written: u32, vector_base: u32 };

/// CPU1's image and VTOR, written into `memory` whichever backend holds it
/// (RA8EMU-571). The engine's own hooks for the image are the caller's.
pub fn seedImage(memory: Guest, image: loaded_image.Image) !Seeded {
    const vector_base = image.vector_base orelse return error.NoVectorTable;
    const written = try guest_load.image(memory, image);
    try primeVectorTable(memory, vector_base);
    return .{ .written = written, .vector_base = vector_base };
}

pub const limits = struct {
    /// Instructions one core runs before the other gets its turn. The chunk
    /// boundary, so a round is one of CPU0's boundaries and the board ticks
    /// between turns rather than inside one.
    pub const round: u32 = cadence.instructions;

    /// Ceiling on a second core's image, the same one CPU0's loader uses.
    pub const image_bytes: usize = 64 * 1024 * 1024;
};

/// CPU1's per-core state beside CPU0's board. Its turns run on the Zig
/// core (second.zig.run.zig), over its own store.
pub const Second = struct {
    /// What CPU1 has done and where it stands.
    state: State = .{},
    watch: fault.Watch = .{},
    /// This core's own Security Attribution Unit. Core-private state, not a
    /// block on the shared bus: the header says what sharing one cost.
    partitions: sau.Sau = sau.Sau.init(),
    /// This core's own MPU table and the guard that enforces it, for the
    /// same reason: a Cortex-M's MPU sits behind its own PPB, so CPU0
    /// programming its regions must leave CPU1's untouched.
    regions: mpu.Mpu = mpu.Mpu.init(),
    guard: mpu_guard.Guard = mpu_guard.Guard.init(),
    /// CPU1's own AIRCR model: its PRIGROUP and its reset requests are its
    /// own, polled after each of its turns.
    control: scb.Scb = scb.Scb.init(),
    /// CPU1's own owed CFSR/HFSR clears, applied after each of its turns.
    clears: fault_clear.Clears = fault_clear.Clears.init(),

    /// A SYSRESETREQ from CPU1 is the part's one software reset: R01AN7883
    /// Table 11 lists a per-core watchdog, lockup and local-memory reset but
    /// a single "Software reset" (AIRCR.SYSRESETREQ), and 6.9 latches it in
    /// RSTSR1.SWRF. So it goes to the board exactly as CPU0's does
    /// (RA8EMU-59). `memory` is CPU1's own, where its AIRCR lives.
    pub fn takeResetRequest(self: *Second, memory: Guest) void {
        const asked = self.control.poll(memory) catch false;
        if (asked) if (self.state.wiring) |wiring| wiring.requestReset();
    }
};

/// CPU1 on the Zig core, for --cpu zig (RA8EMU-234).
pub const zig = @import("zig/zig.zig");

/// CPU1's half of a --cpu zig run (RA8EMU-234).
/// Parking in WFE, re-exported for the same reason.
pub const parking = second_wait;

test "second core seedImage rejects missing vector_base and primes VTOR for valid image" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest: Guest = .{ .store = &store };
    const empty_img: loaded_image.Image = .{ .segments = &.{}, .maps = &.{}, .vector_base = null };
    try std.testing.expectError(error.NoVectorTable, seedImage(guest, empty_img));
    const code = [_]u8{ 0x00, 0x08, 0x00, 0x22, 0x09, 0x00, 0x00, 0x02 };
    const segs = [_]loaded_image.Segment{.{ .vaddr = memmap.mram_base, .paddr = memmap.mram_base, .flags = loaded_image.pf_x, .bytes = &code, .memsz = code.len }};
    const img: loaded_image.Image = .{ .segments = &segs, .maps = &.{}, .vector_base = memmap.mram_base };
    const seeded = try seedImage(guest, img);
    try std.testing.expectEqual(@as(u32, code.len), seeded.written);
    try std.testing.expectEqual(memmap.mram_base, seeded.vector_base);
    try std.testing.expectEqual(memmap.mram_base, try guest.readWord(memmap.scb.vtor));
    var sec: Second = .{};
    sec.takeResetRequest(guest);
}
