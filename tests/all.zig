//! The core test root. `zig build test` compiles this file and all_host.zig
//! as two binaries (RA8EMU-785). Every test file under tests/ is listed in one
//! of them, on the path of the source file it covers (tests/chip/periph/crc_test.zig
//! covers src/chip/periph/crc.zig). gui, interfaces and snapshot tests go in
//! all_host.zig; the rest go here.
const std = @import("std");
test {
    _ = @import("session/boot_auth_test.zig");
    _ = @import("session/write_undo_test.zig");
    _ = @import("session/dwarf/compilation_test.zig");
    _ = @import("session/device_metrics_test.zig");
    _ = @import("chip/core/cpu/memory/touched_test.zig");
    _ = @import("session/run/all.zig");
    _ = @import("session/harness/harness_test.zig");
    _ = @import("session/harness/tap_part_test.zig");
    _ = @import("session/harness/files_test.zig");
    _ = @import("session/board/state_test.zig");
    _ = @import("session/board/grid_test.zig");
    _ = @import("session/harness/snapshot_inventory_test.zig");
    _ = @import("session/harness/stacks_test.zig");
    _ = @import("session/harness/window_test.zig");
    _ = @import("session/harness/rtos_trace_test.zig");
    _ = @import("session/harness/window_machine_test.zig");
    _ = @import("session/board/core_stream_test.zig");
    _ = @import("chip/core/cpu/conformance/coverage_test.zig");
    _ = @import("chip/core/cpu/conformance/suite_test.zig");
    _ = @import("chip/core/cpu/mve/all_test.zig");
    _ = @import("chip/core/cpu/boot_test.zig");
    _ = @import("chip/core/cpu/fp_corpus_test.zig");
    _ = @import("chip/core/cpu/fp_cmp_corpus_test.zig");
    _ = @import("chip/core/cpu/fp_cvt_corpus_test.zig");
    _ = @import("chip/core/cpu/fp_modes_corpus_test.zig");
    _ = @import("chip/core/cpu/lob_corpus_test.zig");
    _ = @import("chip/core/cpu/dsp_corpus_test.zig");
    _ = @import("chip/core/cpu/nnf_corpus_test.zig");
    _ = @import("chip/core/cpu/memory/all_test.zig");
    _ = @import("session/zig/round_test.zig");
    _ = @import("session/zig/wall_test.zig");
    _ = @import("session/zig/cut_bus_test.zig");
    _ = @import("chip/core/cpu/text/all_test.zig");
    _ = @import("chip/core/cpu/ops_test.zig");
    _ = @import("chip/core/cpu/exception/all_test.zig");
    _ = @import("board/board_test.zig");
    _ = @import("session/board/leds_test.zig");
    _ = @import("session/board_boundary_sleep_test.zig");
    _ = @import("host/worker_test.zig");
    _ = @import("session/board/recorded_camera_test.zig");
    _ = @import("session/board/recorded_c6_test.zig");
    _ = @import("session/board/recorded_c6_dns_test.zig");
    _ = @import("session/board/recorded_usbip_test.zig");
    _ = @import("session/board/recorded_usbip_hangup_test.zig");
    _ = @import("board/gauge_replug_test.zig");
    _ = @import("session/board/schedule_test.zig");
    _ = @import("host/all.zig");
    _ = @import("chip/periph/all.zig");
    _ = @import("components/all.zig");
    _ = @import("chip/core/second/core_test.zig");
    _ = @import("chip/core/second_core_reset_test.zig");
    _ = @import("chip/core/second/zig/zig_test.zig");
    _ = @import("chip/core/second/zig/run_test.zig");
    _ = @import("chip/core/second/wiring_test.zig");
    _ = @import("chip/core/second_zig_exceptions_test.zig");
    _ = @import("session/all.zig");
    _ = @import("interfaces/gdb/all.zig");
    _ = @import("interfaces/dap/adapter_test.zig");
    _ = @import("interfaces/dap/inspection_test.zig");
    _ = @import("interfaces/dap/points_test.zig");
    _ = @import("interfaces/dap/reverse_test.zig");
    _ = @import("session/run_slice_test.zig");
    _ = @import("chip/core/undefined_ops_test.zig");
    _ = @import("chip/core/machine/generic_test.zig");
    _ = @import("chip/core/machine/machine_test.zig");
    _ = @import("chip/core/machine/memory_test.zig");
    _ = @import("chip/vendor/renesas/ra8e1/ra8e1_test.zig");
    _ = @import("chip/vendor/renesas/ra4t1/all.zig");
    _ = @import("chip/core/module_place_test.zig");
    _ = @import("chip/core/module_fault_seam_test.zig");
    _ = @import("session/board/attachments_test.zig");
    _ = @import("session/board/attachment_graph_test.zig");
    _ = @import("session/board/attachment_nodes_test.zig");
    _ = @import("session/board/attachment_topology_test.zig");
    _ = @import("session/board/attachment_install_test.zig");
    _ = @import("session/board/attachment_ownership_test.zig");
    _ = @import("tools/all_test.zig");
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
