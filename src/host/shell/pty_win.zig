//! Windows ConPTY pseudoterminal host adapter (`CreatePseudoConsole` + `CreateProcessW`).
const builtin = @import("builtin");
const std = @import("std");
const win32 = @import("../win32.zig");

const windows = std.os.windows;

pub const SpawnOpts = struct {
    shell_z: [*:0]const u8 = "powershell.exe -NoLogo",
    cwd_z: ?[*:0]const u8 = null,
    cols: u16 = 80,
    rows: u16 = 24,
};

pub const WinPty = struct {
    hpc: win32.HPCON,
    in_write: win32.HANDLE,
    out_read: win32.HANDLE,
    proc_handle: win32.HANDLE,
    exited: bool = false,
    exit_code: i32 = 0,
    closed: bool = false,

    pub fn spawn(opts: anytype) !WinPty {
        if (builtin.os.tag != .windows) return error.Unsupported;

        var in_read: win32.HANDLE = undefined;
        var in_write: win32.HANDLE = undefined;
        if (!win32.CreatePipe(&in_read, &in_write, null, 0).toBool()) return error.PipeFailed;
        errdefer windows.CloseHandle(in_write);

        var out_read: win32.HANDLE = undefined;
        var out_write: win32.HANDLE = undefined;
        if (!win32.CreatePipe(&out_read, &out_write, null, 0).toBool()) {
            windows.CloseHandle(in_read);
            return error.PipeFailed;
        }
        errdefer windows.CloseHandle(out_read);

        const size = clampCoord(opts.cols, opts.rows);
        var hpc: win32.HPCON = undefined;
        const hr = win32.CreatePseudoConsole(size, in_read, out_write, 0, &hpc);
        if (hr < 0) {
            windows.CloseHandle(in_read);
            windows.CloseHandle(out_write);
            return error.PseudoConsoleFailed;
        }
        errdefer win32.ClosePseudoConsole(hpc);

        // ConPTY duplicates the pipe ends it owns; close our copies after CreatePseudoConsole.
        windows.CloseHandle(in_read);
        windows.CloseHandle(out_write);

        var attr_size: usize = 0;
        _ = win32.InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
        var attr_buf: [256]u8 align(8) = undefined;
        if (attr_size == 0 or attr_size > attr_buf.len) return error.AttributeListFailed;
        if (!win32.InitializeProcThreadAttributeList(&attr_buf, 1, 0, &attr_size).toBool()) {
            return error.AttributeListFailed;
        }
        defer win32.DeleteProcThreadAttributeList(&attr_buf);

        // Pass `hpc` directly as `lpValue` (not `&hpc`).
        if (!win32.UpdateProcThreadAttribute(
            &attr_buf,
            0,
            win32.proc_thread_attribute_pseudoconsole,
            hpc,
            @sizeOf(win32.HPCON),
            null,
            null,
        ).toBool()) {
            return error.AttributeListFailed;
        }

        var si: win32.STARTUPINFOEXW = std.mem.zeroes(win32.STARTUPINFOEXW);
        si.StartupInfo.cb = @sizeOf(win32.STARTUPINFOEXW);
        si.StartupInfo.dwFlags = win32.startf_usestdhandles;
        si.lpAttributeList = &attr_buf;

        var cwd_w: [512:0]u16 = undefined;
        const cwd_ptr: ?[*:0]const u16 = if (opts.cwd_z) |c| blk: {
            const cwd_slice = std.mem.span(c);
            if (cwd_slice.len == 0) break :blk null;
            break :blk try utf8ToWideZ(cwd_slice, &cwd_w);
        } else null;

        var cmd_w: [512:0]u16 = undefined;
        _ = try utf8ToWideZ(std.mem.span(opts.shell_z), &cmd_w);

        var pi: win32.ProcessInfo = std.mem.zeroes(win32.ProcessInfo);
        var ok = win32.CreateProcessW(
            null,
            &cmd_w,
            null,
            null,
            .FALSE,
            win32.extended_startupinfo_present,
            null,
            cwd_ptr,
            &si.StartupInfo,
            &pi,
        );
        if (!ok.toBool()) {
            _ = try utf8ToWideZ("cmd.exe", &cmd_w);
            ok = win32.CreateProcessW(
                null,
                &cmd_w,
                null,
                null,
                .FALSE,
                win32.extended_startupinfo_present,
                null,
                cwd_ptr,
                &si.StartupInfo,
                &pi,
            );
            if (!ok.toBool()) return error.SpawnFailed;
        }
        windows.CloseHandle(pi.thread);

        return .{
            .hpc = hpc,
            .in_write = in_write,
            .out_read = out_read,
            .proc_handle = pi.process,
        };
    }

    pub fn readNonBlocking(self: *WinPty, into: []u8) !?usize {
        if (builtin.os.tag != .windows) return error.Unsupported;
        if (self.closed or into.len == 0) return null;
        var avail: win32.DWORD = 0;
        if (!win32.PeekNamedPipe(self.out_read, null, 0, null, &avail, null).toBool()) {
            return 0;
        }
        if (avail == 0) return null;
        const to_read: win32.DWORD = @intCast(@min(@as(usize, avail), into.len));
        var got: win32.DWORD = 0;
        if (!win32.ReadFile(self.out_read, into.ptr, to_read, &got, null).toBool()) {
            return 0;
        }
        return @intCast(got);
    }

    pub fn writeAll(self: *WinPty, data: []const u8) !void {
        if (builtin.os.tag != .windows) return error.Unsupported;
        if (self.closed) return error.Closed;
        var off: usize = 0;
        while (off < data.len) {
            const chunk: win32.DWORD = @intCast(@min(data.len - off, std.math.maxInt(win32.DWORD)));
            var written: win32.DWORD = 0;
            if (!win32.WriteFile(self.in_write, data[off..].ptr, chunk, &written, null).toBool()) {
                return error.WriteFailed;
            }
            if (written == 0) return error.EndOfStream;
            off += @intCast(written);
        }
    }

    pub fn resize(self: *WinPty, cols: u16, rows: u16) !void {
        if (builtin.os.tag != .windows) return error.Unsupported;
        if (self.closed) return error.Closed;
        const hr = win32.ResizePseudoConsole(self.hpc, clampCoord(cols, rows));
        if (hr < 0) return error.ResizeFailed;
    }

    pub fn pollExit(self: *WinPty) ?i32 {
        if (builtin.os.tag != .windows or self.exited) {
            return if (self.exited) self.exit_code else null;
        }
        if (self.closed) return null;
        var code: win32.DWORD = 0;
        if (!win32.GetExitCodeProcess(self.proc_handle, &code).toBool()) return null;
        if (code == win32.still_active) return null;
        self.exited = true;
        self.exit_code = @bitCast(code);
        return self.exit_code;
    }

    pub fn close(self: *WinPty) void {
        if (builtin.os.tag != .windows or self.closed) return;
        self.closed = true;
        windows.CloseHandle(self.in_write);
        if (!self.exited) {
            _ = win32.TerminateProcess(self.proc_handle, 1);
            self.exited = true;
        }
        win32.ClosePseudoConsole(self.hpc);
        windows.CloseHandle(self.out_read);
        windows.CloseHandle(self.proc_handle);
    }
};

fn clampCoord(cols: u16, rows: u16) win32.COORD {
    return .{
        .X = @max(@as(i16, 1), @as(i16, @intCast(@min(cols, 1000)))),
        .Y = @max(@as(i16, 1), @as(i16, @intCast(@min(rows, 1000)))),
    };
}

fn utf8ToWideZ(src: []const u8, buf: *[512:0]u16) ![*:0]u16 {
    const len = try std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], src);
    buf[len] = 0;
    return buf[0..len :0].ptr;
}
