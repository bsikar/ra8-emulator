//! The core test root. `zig build test` compiles this file and all_host.zig
//! as two binaries (RA8EMU-785). Every test file under tests/ is listed in one
//! of them, on the path of the source file it covers (tests/chip/periph/crc.zig
//! covers src/chip/periph/crc.zig). gui, interfaces and snapshot tests go in
//! all_host.zig; the rest go here.
const std = @import("std");
test {
    _ = @import("session/boot_auth.zig");
    _ = @import("session/write_undo.zig");
    _ = @import("session/dwarf/compilation.zig");
    _ = @import("session/device_metrics.zig");
    _ = @import("session/run/all.zig");
    _ = @import("session/harness/harness.zig");
    _ = @import("session/harness/tap_part.zig");
    _ = @import("session/harness/files.zig");
    _ = @import("session/board/state.zig");
    _ = @import("session/board/grid.zig");
    _ = @import("session/harness/snapshot_inventory.zig");
    _ = @import("session/harness/stacks.zig");
    _ = @import("session/harness/window.zig");
    _ = @import("session/harness/rtos_trace.zig");
    _ = @import("session/harness/window_machine.zig");
    _ = @import("session/board/core_stream.zig");
    _ = @import("chip/core/cpu/conformance/coverage.zig");
    _ = @import("chip/core/cpu/conformance/suite.zig");
    _ = @import("chip/core/cpu/boot.zig");
    _ = @import("chip/core/cpu/fp_corpus.zig");
    _ = @import("chip/core/cpu/fp_cmp_corpus.zig");
    _ = @import("chip/core/cpu/fp_cvt_corpus.zig");
    _ = @import("chip/core/cpu/fp_modes_corpus.zig");
    _ = @import("chip/core/cpu/lob_corpus.zig");
    _ = @import("chip/core/cpu/dsp_corpus.zig");
    _ = @import("chip/core/cpu/nnf_corpus.zig");
    _ = @import("chip/core/cpu/memory/all.zig");
    _ = @import("session/zig/round.zig");
    _ = @import("session/zig/wall.zig");
    _ = @import("session/zig/cut_bus.zig");
    _ = @import("chip/core/cpu/text/all.zig");
    _ = @import("chip/core/cpu/ops.zig");
    _ = @import("chip/core/cpu/exception/all.zig");
    _ = @import("board/board.zig");
    _ = @import("board/irq_nmi.zig");
    _ = @import("board/dmac_delsr.zig");
    _ = @import("session/board/leds.zig");
    _ = @import("board/adc_elc_poeg.zig");
    _ = @import("session/board_boundary_sleep.zig");
    _ = @import("host/worker.zig");
    _ = @import("session/board/recorded_camera.zig");
    _ = @import("session/board/recorded_c6.zig");
    _ = @import("session/board/recorded_c6_dns.zig");
    _ = @import("session/board/recorded_usbip.zig");
    _ = @import("session/board/recorded_usbip_hangup.zig");
    _ = @import("board/gauge_replug.zig");
    _ = @import("session/board/schedule.zig");
    _ = @import("host/all.zig");
    _ = @import("chip/periph/all.zig");
    _ = @import("components/all.zig");
    _ = @import("chip/core/second/core.zig");
    _ = @import("chip/core/second_core_reset.zig");
    _ = @import("chip/core/second/zig/zig.zig");
    _ = @import("chip/core/second/zig/run.zig");
    _ = @import("chip/core/second/wiring.zig");
    _ = @import("chip/core/second_zig_exceptions.zig");
    _ = @import("session/all.zig");
    _ = @import("interfaces/gdb/all.zig");
    _ = @import("interfaces/dap/adapter.zig");
    _ = @import("interfaces/dap/inspection.zig");
    _ = @import("interfaces/dap/points.zig");
    _ = @import("interfaces/dap/reverse.zig");
    _ = @import("session/run_slice.zig");
    _ = @import("chip/core/undefined_ops.zig");
    _ = @import("chip/core/machine/generic.zig");
    _ = @import("chip/core/machine/machine.zig");
    _ = @import("chip/core/machine/memory.zig");
    _ = @import("chip/vendor/renesas/ra8e1/ra8e1.zig");
    _ = @import("chip/vendor/renesas/ra4t1/all.zig");
    _ = @import("chip/core/module_place.zig");
    _ = @import("chip/core/module_fault_seam.zig");
    _ = @import("session/board/attachments.zig");
    _ = @import("session/board/attachment_graph.zig");
    _ = @import("session/board/attachment_nodes.zig");
    _ = @import("session/board/attachment_topology.zig");
    _ = @import("session/board/attachment_install.zig");
    _ = @import("session/board/attachment_ownership.zig");
    _ = @import("fuzz_hardening.zig");
    _ = @import("tools/all.zig");
    const ra8 = @import("ra8");
    inline for (.{
        ra8.chip.core,
        ra8.chip.periph,
        ra8.chip.vendor,
        ra8.board,
        ra8.board.vendor,
        ra8.session,
        ra8.rpc,
        ra8.gdb,
        @import("cli_app"),
    }) |module| std.testing.refAllDecls(module);
}
