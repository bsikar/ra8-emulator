//! Win32 calls the Windows arms need that Zig 0.17's std no longer exports
//! (RA8EMU-827). Kept in one place so each Windows arm declares nothing itself.
const builtin = @import("builtin");
const std = @import("std");

const windows = std.os.windows;

pub const HANDLE = windows.HANDLE;
pub const DWORD = windows.DWORD;
pub const BOOL = windows.BOOL;
pub const invalid_handle = windows.INVALID_HANDLE_VALUE;

/// GetStdHandle selectors for the process's stdin and stdout.
pub const std_input: DWORD = @bitCast(@as(i32, -10));
pub const std_output: DWORD = @bitCast(@as(i32, -11));

pub extern "kernel32" fn GetStdHandle(which: DWORD) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn CreatePipe(
    read: *HANDLE,
    write: *HANDLE,
    security: ?*anyopaque,
    size: DWORD,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: DWORD,
    share: DWORD,
    security: ?*anyopaque,
    creation: DWORD,
    flags: DWORD,
    template: ?HANDLE,
) callconv(.winapi) HANDLE;
pub extern "kernel32" fn ReadFile(
    file: HANDLE,
    into: [*]u8,
    len: DWORD,
    read: ?*DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn WriteFile(
    file: HANDLE,
    from: [*]const u8,
    len: DWORD,
    written: ?*DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn PeekNamedPipe(
    pipe: HANDLE,
    into: ?*anyopaque,
    len: DWORD,
    read: ?*DWORD,
    available: ?*DWORD,
    left: ?*DWORD,
) callconv(.winapi) BOOL;

/// The process's own std handle, or `invalid_handle` when it has none.
pub fn stdHandle(which: DWORD) HANDLE {
    return GetStdHandle(which) orelse invalid_handle;
}

/// Bytes waiting in a pipe; null once the pipe has broken or is not a pipe.
pub fn pipeWaiting(pipe: HANDLE) ?DWORD {
    var available: DWORD = 0;
    if (!PeekNamedPipe(pipe, null, 0, null, &available, null).toBool()) return null;
    return available;
}

/// WSAPOLLFD, and the WSAPoll bits the serve front asks for (RA8EMU-828).
pub const PollFd = extern struct { fd: HANDLE, events: i16, revents: i16 };
pub const poll_in: i16 = 0x0300;
pub const poll_out: i16 = 0x0010;
pub const poll_hup: i16 = 0x0002;
pub const poll_err: i16 = 0x0001;
pub const msg_peek: c_int = 0x2;
pub const wsa_would_block: c_int = 10035;

pub extern "ws2_32" fn WSAPoll(fds: [*]PollFd, count: c_ulong, timeout_ms: c_int) callconv(.winapi) c_int;
pub extern "ws2_32" fn send(socket: HANDLE, from: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
pub extern "ws2_32" fn recv(socket: HANDLE, into: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
pub const CtrlHandler = *const fn (event: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleCtrlHandler(handler: ?CtrlHandler, add: BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;

pub const ProcessInfo = extern struct { process: HANDLE, thread: HANDLE, process_id: DWORD, thread_id: DWORD };
pub extern "kernel32" fn CreateProcessW(
    app: ?[*:0]const u16,
    command: [*:0]u16,
    process_security: ?*anyopaque,
    thread_security: ?*anyopaque,
    inherit: BOOL,
    flags: DWORD,
    environment: ?*anyopaque,
    cwd: ?[*:0]const u16,
    startup: *windows.STARTUPINFOW,
    info: *ProcessInfo,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetHandleInformation(handle: HANDLE, mask: DWORD, flags: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetProcessId(handle: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn AttachConsole(process_id: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn FreeConsole() callconv(.winapi) BOOL;
pub extern "kernel32" fn GenerateConsoleCtrlEvent(event: DWORD, group: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn SuspendThread(thread: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn ResumeThread(thread: HANDLE) callconv(.winapi) DWORD;
pub extern "kernel32" fn TerminateProcess(process: HANDLE, exit_code: DWORD) callconv(.winapi) BOOL;

pub extern "kernel32" fn CreateJobObjectW(security: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetInformationJobObject(
    job: HANDLE,
    class: c_int,
    info: *const anyopaque,
    length: DWORD,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn TerminateJobObject(job: HANDLE, code: DWORD) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetComputerNameW(name: [*]u16, length: *DWORD) callconv(.winapi) BOOL;

pub const HPCON = HANDLE;
pub const HRESULT = i32;
pub const COORD = extern struct { X: i16, Y: i16 };
pub const STARTUPINFOEXW = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: ?*anyopaque,
};
pub const extended_startupinfo_present: DWORD = 0x0008_0000;
pub const startf_usestdhandles: DWORD = 0x0000_0100;
pub const proc_thread_attribute_pseudoconsole: usize = 0x0002_0016;
pub const still_active: DWORD = 259;

pub extern "kernel32" fn CreatePseudoConsole(
    size: COORD,
    hInput: HANDLE,
    hOutput: HANDLE,
    dwFlags: DWORD,
    phPC: *HPCON,
) callconv(.winapi) HRESULT;
pub extern "kernel32" fn ResizePseudoConsole(hPC: HPCON, size: COORD) callconv(.winapi) HRESULT;
pub extern "kernel32" fn ClosePseudoConsole(hPC: HPCON) callconv(.winapi) void;
pub extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?*anyopaque,
    dwAttributeCount: DWORD,
    dwFlags: DWORD,
    lpSize: *usize,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: *anyopaque,
    dwFlags: DWORD,
    Attribute: usize,
    lpValue: ?*anyopaque,
    cbSize: usize,
    lpPreviousValue: ?*anyopaque,
    lpReturnSize: ?*usize,
) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: *anyopaque) callconv(.winapi) void;
pub extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;

/// Win32 JOBOBJECT_EXTENDED_LIMIT_INFORMATION (information class 9).
pub const JobLimits = extern struct {
    basic: extern struct {
        process_time: i64 = 0,
        job_time: i64 = 0,
        flags: DWORD = 0,
        min_working_set: usize = 0,
        max_working_set: usize = 0,
        active_processes: DWORD = 0,
        affinity: usize = 0,
        priority: DWORD = 0,
        scheduling: DWORD = 0,
    } = .{},
    io_counters: [6]u64 = @splat(0),
    process_memory: usize = 0,
    job_memory: usize = 0,
    peak_process_memory: usize = 0,
    peak_job_memory: usize = 0,
};

const win32 = @This();

// Io.net owns AFD handles on Zig 0.17 Windows. These boundary calls need
// actual Winsock sockets, so this fixture creates both ends through ws2_32.
const Sockets = if (builtin.os.tag == .windows) struct {
    const Address = extern struct {
        family: u16 = 2,
        port: u16 = 0,
        address: u32 = std.mem.nativeToBig(u32, 0x7f00_0001),
        zero: [8]u8 = @splat(0),
    };
    extern "ws2_32" fn WSAStartup(version: u16, data: *[512]u8) callconv(.winapi) c_int;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) win32.HANDLE;
    extern "ws2_32" fn bind(fd: win32.HANDLE, address: *const Address, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockname(fd: win32.HANDLE, address: *Address, len: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(fd: win32.HANDLE, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(fd: win32.HANDLE, address: *const Address, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(fd: win32.HANDLE, address: ?*Address, len: ?*c_int) callconv(.winapi) win32.HANDLE;
    extern "ws2_32" fn closesocket(fd: win32.HANDLE) callconv(.winapi) c_int;

    fn pair() ![2]win32.HANDLE {
        var data: [512]u8 align(8) = undefined;
        try std.testing.expectEqual(@as(c_int, 0), WSAStartup(0x0202, &data));
        errdefer _ = WSACleanup();
        const server = socket(2, 1, 0);
        try std.testing.expect(server != win32.invalid_handle);
        defer _ = closesocket(server);
        var address: Address = .{};
        try std.testing.expectEqual(@as(c_int, 0), bind(server, &address, @sizeOf(Address)));
        var size: c_int = @sizeOf(Address);
        try std.testing.expectEqual(@as(c_int, 0), getsockname(server, &address, &size));
        try std.testing.expectEqual(@as(c_int, 0), listen(server, 1));
        const client = socket(2, 1, 0);
        try std.testing.expect(client != win32.invalid_handle);
        errdefer _ = closesocket(client);
        try std.testing.expectEqual(@as(c_int, 0), connect(client, &address, size));
        const peer = accept(server, null, null);
        try std.testing.expect(peer != win32.invalid_handle);
        return .{ client, peer };
    }
} else struct {};

test "std handle selectors match STD_INPUT_HANDLE and STD_OUTPUT_HANDLE" {
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF6), win32.std_input);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF5), win32.std_output);
}

test "the Windows socket boundary sends bytes and reports peer closure" {
    if (builtin.os.tag != .windows) return;
    const ends = try Sockets.pair();
    defer _ = Sockets.WSACleanup();
    defer _ = Sockets.closesocket(ends[1]);
    var client_open = true;
    defer if (client_open) {
        _ = Sockets.closesocket(ends[0]);
    };
    try std.testing.expectEqual(@as(c_int, 4), win32.send(ends[0], "ping", 4, 0));
    var bytes: [4]u8 = undefined;
    var count: usize = 0;
    while (count < bytes.len) {
        const got = win32.recv(ends[1], bytes[count..].ptr, @intCast(bytes.len - count), 0);
        try std.testing.expect(got > 0);
        count += @intCast(got);
    }
    try std.testing.expectEqualStrings("ping", &bytes);
    _ = Sockets.closesocket(ends[0]);
    client_open = false;
    try std.testing.expectEqual(@as(c_int, 0), win32.recv(ends[1], &bytes, bytes.len, 0));
}
