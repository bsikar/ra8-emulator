//! Pseudoterminal host adapter (Linux `/dev/ptmx` + `/dev/pts/N`).
const builtin = @import("builtin");
const std = @import("std");

pub const supported = builtin.os.tag == .linux;

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

const tiocsptlck: c_ulong = 0x40045431;
const tiocgptn: c_ulong = 0x80045430;
const tiocswinsz: c_ulong = 0x5414;
const tiocsctty: c_ulong = 0x540E;
const wnohang: c_int = 1;
const sighup: c_int = 1;
const sigterm: c_int = 15;
const sigkill: c_int = 9;
const close_grace_ms: u32 = 500;
const close_poll_ms: u32 = 10;

const c_sys = if (builtin.os.tag == .linux) struct {
    extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
    extern "c" fn fork() std.posix.pid_t;
    extern "c" fn setsid() std.posix.pid_t;
    extern "c" fn dup2(oldfd: c_int, newfd: c_int) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn waitpid(pid: std.posix.pid_t, status: *c_int, options: c_int) std.posix.pid_t;
    extern "c" fn kill(pid: std.posix.pid_t, sig: c_int) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn usleep(usec: c_uint) c_int;
} else struct {};

pub const SpawnOpts = struct {
    shell_z: [*:0]const u8 = "/bin/sh",
    cwd_z: ?[*:0]const u8 = null,
    cols: u16 = 80,
    rows: u16 = 24,
};

pub const Pty = struct {
    host_fd: std.posix.fd_t,
    child_pid: std.posix.pid_t,
    exited: bool = false,
    exit_code: i32 = 0,

    pub fn spawn(opts: SpawnOpts) !Pty {
        if (!supported) return error.Unsupported;
        const host_fd = try openPtmx();
        errdefer _ = std.c.close(host_fd);
        var unlock: c_int = 0;
        if (c_sys.ioctl(host_fd, tiocsptlck, &unlock) != 0) return error.PtyUnlockFailed;
        var pty_num: c_uint = 0;
        if (c_sys.ioctl(host_fd, tiocgptn, &pty_num) != 0) return error.PtyNumberFailed;
        var peer_buf: [32:0]u8 = undefined;
        const peer_slice = try std.fmt.bufPrint(&peer_buf, "/dev/pts/{d}", .{pty_num});
        peer_buf[peer_slice.len] = 0;
        const winsz: Winsize = .{
            .ws_row = if (opts.rows > 0) opts.rows else 24,
            .ws_col = if (opts.cols > 0) opts.cols else 80,
        };
        const pid = c_sys.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) runChild(host_fd, &peer_buf, winsz, opts);
        _ = c_sys.ioctl(host_fd, tiocswinsz, &winsz);
        return .{ .host_fd = host_fd, .child_pid = pid };
    }

    pub fn readNonBlocking(self: *Pty, into: []u8) !?usize {
        if (!supported) return error.Unsupported;
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.host_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&fds, 0) catch return null;
        if (ready == 0) return null;
        if (fds[0].revents & std.posix.POLL.NVAL != 0) return error.InvalidDescriptor;
        const n = std.posix.read(self.host_fd, into) catch |err| switch (err) {
            error.WouldBlock => return null,
            error.InputOutput, error.ConnectionResetByPeer => return 0,
            else => return err,
        };
        return n;
    }

    pub fn writeAll(self: *Pty, data: []const u8) !void {
        if (!supported) return error.Unsupported;
        var off: usize = 0;
        var spins: usize = 0;
        while (off < data.len) {
            const rc = c_sys.write(self.host_fd, data[off..].ptr, data.len - off);
            if (rc > 0) {
                off += @intCast(rc);
                spins = 0;
                continue;
            }
            if (rc == 0) return error.EndOfStream;
            const err = std.posix.errno(rc);
            if (err == .INTR) continue;
            if (err == .AGAIN and spins < 64) {
                spins += 1;
                var fds = [_]std.posix.pollfd{
                    .{ .fd = self.host_fd, .events = std.posix.POLL.OUT, .revents = 0 },
                };
                _ = std.posix.poll(&fds, 5) catch return error.WriteFailed;
                continue;
            }
            return error.WriteFailed;
        }
    }

    pub fn resize(self: *Pty, cols: u16, rows: u16) !void {
        if (!supported) return error.Unsupported;
        const winsz: Winsize = .{
            .ws_row = if (rows > 0) rows else 24,
            .ws_col = if (cols > 0) cols else 80,
        };
        if (c_sys.ioctl(self.host_fd, tiocswinsz, &winsz) != 0) return error.ResizeFailed;
    }

    pub fn pollExit(self: *Pty) ?i32 {
        if (!supported or self.exited) return if (self.exited) self.exit_code else null;
        var status: c_int = 0;
        const res = c_sys.waitpid(self.child_pid, &status, wnohang);
        if (res <= 0) return null;
        self.exited = true;
        if ((status & 0x7f) == 0) {
            self.exit_code = (status >> 8) & 0xff;
        } else {
            self.exit_code = 128 + (status & 0x7f);
        }
        return self.exit_code;
    }

    /// Close the host end first so the shell reads EOF/SIGHUP, ask its whole
    /// session (the child is a session leader, so its process group id is its
    /// pid) to exit, wait a bounded time, then SIGKILL. Never blocks forever on
    /// a shell that ignores SIGTERM.
    pub fn close(self: *Pty) void {
        if (!supported) return;
        if (self.host_fd >= 0) {
            _ = std.c.close(self.host_fd);
            self.host_fd = -1;
        }
        if (self.exited or self.child_pid <= 0) return;
        _ = c_sys.kill(-self.child_pid, sighup);
        _ = c_sys.kill(-self.child_pid, sigterm);
        var waited_ms: u32 = 0;
        while (waited_ms < close_grace_ms) : (waited_ms += close_poll_ms) {
            if (self.reaped()) return;
            _ = c_sys.usleep(close_poll_ms * 1000);
        }
        if (self.reaped()) return;
        _ = c_sys.kill(-self.child_pid, sigkill);
        _ = c_sys.kill(self.child_pid, sigkill);
        var status: c_int = 0;
        while (c_sys.waitpid(self.child_pid, &status, 0) < 0 and
            std.posix.errno(@as(isize, -1)) == .INTR)
        {}
        self.exited = true;
    }

    fn reaped(self: *Pty) bool {
        var status: c_int = 0;
        const res = c_sys.waitpid(self.child_pid, &status, wnohang);
        if (res == 0) return false;
        self.exited = true;
        return true;
    }
};

fn openPtmx() !std.posix.fd_t {
    const z = try std.posix.toPosixPath("/dev/ptmx");
    while (true) {
        const rc = std.posix.system.open(
            &z,
            .{ .ACCMODE = .RDWR, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true },
            @as(c_uint, 0),
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return error.PtmxOpenFailed,
        }
    }
}

fn runChild(host_fd: std.posix.fd_t, peer_z: [*:0]const u8, winsz: Winsize, opts: SpawnOpts) noreturn {
    _ = c_sys.setsid();
    const peer_rc = std.posix.system.open(peer_z, .{ .ACCMODE = .RDWR }, @as(c_uint, 0));
    if (std.posix.errno(peer_rc) != .SUCCESS) c_sys._exit(126);
    const peer_fd: std.posix.fd_t = @intCast(peer_rc);
    _ = c_sys.ioctl(peer_fd, tiocsctty, @as(c_int, 0));
    _ = c_sys.ioctl(peer_fd, tiocswinsz, &winsz);
    _ = c_sys.dup2(peer_fd, 0);
    _ = c_sys.dup2(peer_fd, 1);
    _ = c_sys.dup2(peer_fd, 2);
    if (peer_fd > 2) _ = std.c.close(peer_fd);
    _ = std.c.close(host_fd);
    if (opts.cwd_z) |dir_z| {
        if (c_sys.chdir(dir_z) != 0) c_sys._exit(126);
    }
    _ = c_sys.setenv("TERM", "xterm-256color", 1);
    const args = [_:null]?[*:0]const u8{ opts.shell_z, "-i", null };
    _ = c_sys.execv(opts.shell_z, &args);
    const fallback = [_:null]?[*:0]const u8{ "/bin/sh", "-i", null };
    _ = c_sys.execv("/bin/sh", &fallback);
    c_sys._exit(127);
}

test "Pty.close is idempotent and guards non-positive child pids" {
    var pty: Pty = .{ .host_fd = -1, .child_pid = 0, .exited = false };
    pty.close();
    pty.close();
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), pty.host_fd);
}
