//! cli_app: the command line application's own files (ADR 0004 in the
//! knowledge base, RA8EMU-A-2), as the module that ra8_emulator (main.zig)
//! and the tests import. It is given every emulator library.
pub const artifacts = @import("artifacts/main.zig");
pub const camera_source = @import("camera_source.zig");
pub const card = @import("card/card.zig");
pub const cli = @import("cli.zig");
pub const cli_diag = @import("cli_diag.zig");
pub const cluster = @import("cluster/root.zig");
pub const coverage = @import("coverage/root.zig");
pub const ctl = @import("ctl/ctl.zig");
pub const custodian_flags = @import("custodian_flags.zig");
pub const eink_log = @import("eink_log.zig");
pub const fuzz = @import("fuzz/root.zig");
pub const map_main = @import("map_main.zig");
pub const mcp_entry = @import("mcp_entry.zig");
pub const probe_agent = @import("probe_agent.zig");
pub const probe_ctl = @import("probe_ctl.zig");
pub const probe_dispatch = @import("probe_dispatch.zig");
pub const probe_stage = @import("probe_stage.zig");
pub const probe_tcp = @import("probe_tcp.zig");
pub const serve = @import("serve/serve.zig");
pub const session_ctl = @import("session_ctl.zig");
pub const target_bindings = @import("serve/targets.zig");
pub const target_ctl = @import("ctl/targets.zig");
pub const token_cli = @import("token_cli.zig");
pub const usb_disk_option = @import("usb_disk_option.zig");

pub const ctl_write = ctl.write;
pub const dap = @import("dap.zig");
pub const debug_front = @import("debug_front.zig");
pub const gif_out = @import("gif_out.zig");
pub const hil_memprobe = @import("hil_memprobe.zig");
pub const history_branch_cli = @import("history_branch_cli.zig");
pub const history_cli = @import("history_cli.zig");
pub const history_maint_cli = @import("history_maint_cli.zig");
pub const history_replay_elf_cli = @import("history_replay_elf_cli.zig");
pub const host = @import("host/host.zig");
pub const image_file = @import("image_file.zig");
pub const parts = @import("parts.zig");
pub const report = @import("report.zig");
pub const session_run = @import("session_run.zig");
pub const sweep = @import("sweep/sweep.zig");
pub const video_out = @import("video_out.zig");
pub const web = @import("web.zig");
pub const zig = @import("zig/zig.zig");

test {
    _ = artifacts;
    _ = camera_source;
    _ = cli;
    _ = cli_diag;
    _ = cluster;
    _ = coverage;
    _ = ctl;
    _ = dap;
    _ = debug_front;
    _ = fuzz;
    _ = gif_out;
    _ = hil_memprobe;
    _ = history_branch_cli;
    _ = history_cli;
    _ = host;
    _ = probe_agent;
    _ = probe_ctl;
    _ = probe_dispatch;
    _ = probe_stage;
    _ = probe_tcp;
    _ = report;
    _ = serve;
    _ = session_ctl;
    _ = sweep;
    _ = token_cli;
    _ = usb_disk_option;
    _ = video_out;
    _ = web;
    _ = zig;
}
