//! Non-overwriting directory moves and Linux-only native-peer relocation.
//!
//! Platform scope:
//! - Cross-platform (`linux`, `macos`, `windows`): `preserve` (`move.zig`) and
//!   `directory` (`tree.zig`) perform same-volume non-overwriting renames via
//!   `std.Io.Dir.renamePreserve` (or `renameat2(RENAME_NOREPLACE)` on Linux).
//! - Linux-only: the WSL/Linux native-peer relocation bridge (`bridge.zig`,
//!   `collector.zig`, `deadline.zig`, `dispatch.zig`) and the v9fs/drvfs
//!   hardlink-unlink fallback (`file.zig`) rely on Linux `pidfd`/`renameat2`/
//!   `statx`/`linkat` syscalls and return `error.OperationUnsupported` on
//!   macOS and Windows (`windows.zig` serves only as the `--internal-host-move`
//!   peer child invoked from WSL).
pub const bridge = @import("bridge.zig");
pub const collector = @import("collector.zig");
pub const context = @import("context.zig");
pub const deadline = @import("deadline.zig");
pub const dispatch = @import("dispatch.zig");
pub const file = @import("file.zig");
pub const intent = @import("intent.zig");
pub const linux = @import("linux.zig");
const move = @import("move.zig");
pub const peer = @import("peer.zig");
pub const probe = @import("probe.zig");
pub const provider = @import("provider.zig");
pub const proxy = @import("proxy.zig");
pub const receipt = @import("receipt.zig");
pub const recovery = @import("recovery.zig");
pub const tree = @import("tree.zig");
pub const verify = @import("verify.zig");
pub const window = @import("window.zig");
pub const windows = @import("windows.zig");
pub const wire = @import("wire.zig");

pub const directory = tree.directory;
pub const preserve = move.preserve;

test {
    _ = bridge;
    _ = collector;
    _ = context;
    _ = deadline;
    _ = dispatch;
    _ = file;
    _ = intent;
    _ = linux;
    _ = move;
    _ = peer;
    _ = probe;
    _ = provider;
    _ = proxy;
    _ = receipt;
    _ = recovery;
    _ = tree;
    _ = verify;
    _ = window;
    _ = windows;
    _ = wire;
}
