//! Executable JIT code-cache arena with strict W^X protection (RA8EMU-1426).
//!
//! Allocates anonymous RW pages via POSIX `mmap` and toggles between
//! `PROT_READ | PROT_WRITE` and `PROT_READ | PROT_EXEC` via `mprotect`,
//! never mapping writable and executable simultaneously.
const builtin = @import("builtin");
const std = @import("std");

pub const default_capacity: usize = 2 * 1024 * 1024;
pub const code_align: usize = 16;
const page_size: usize = std.heap.page_size_min;

pub const Error = error{
    UnsupportedPlatform,
    InvalidCapacity,
    OutOfMemory,
    ProtectFailed,
    NotWritable,
    ArenaFull,
};

pub const Protection = enum {
    writable,
    executable,
};

// Exclude .macos until MAP_JIT + pthread_jit_write_protect_np + sys_icache_invalidate
// are wired and verified on Apple Silicon.
const is_posix_jit = switch (builtin.os.tag) {
    .linux, .freebsd, .netbsd, .openbsd => true,
    else => false,
};

pub const Arena = struct {
    mem: []align(page_size) u8 = &.{},
    cursor: usize = 0,
    prot: Protection = .writable,
    generation: u64 = 1,
    resets: u64 = 0,
    seal_count: u64 = 0,

    pub fn init(requested_capacity: usize) Error!Arena {
        if (!is_posix_jit) return error.UnsupportedPlatform;
        if (requested_capacity == 0) return error.InvalidCapacity;
        const runtime_page = std.heap.pageSize();
        if (requested_capacity > std.math.maxInt(usize) - (runtime_page - 1)) return error.InvalidCapacity;
        const cap = std.mem.alignForward(usize, requested_capacity, runtime_page);
        const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
        const mapped = std.posix.mmap(null, cap, prot, flags, -1, 0) catch return error.OutOfMemory;
        return .{
            .mem = mapped,
            .cursor = 0,
            .prot = .writable,
            .generation = 1,
        };
    }

    pub fn deinit(self: *Arena) void {
        if (is_posix_jit and self.mem.len > 0) {
            std.posix.munmap(self.mem);
        }
        self.mem = &.{};
        self.cursor = 0;
        self.prot = .writable;
    }

    pub fn capacity(self: *const Arena) usize {
        return self.mem.len;
    }

    pub fn used(self: *const Arena) usize {
        return self.cursor;
    }

    pub fn remaining(self: *const Arena) usize {
        return self.mem.len - self.cursor;
    }

    pub fn isExecutable(self: *const Arena) bool {
        return self.prot == .executable;
    }

    /// Transition pages from RX to RW before emitting machine code (W^X).
    pub fn unsealWrite(self: *Arena) Error!void {
        if (self.prot == .writable) return;
        if (!is_posix_jit) return error.UnsupportedPlatform;
        if (!protectPages(self.mem.ptr, self.mem.len, .{ .READ = true, .WRITE = true })) return error.ProtectFailed;
        self.prot = .writable;
    }

    /// Transition pages from RW to RX before executing machine code (W^X).
    pub fn sealExec(self: *Arena) Error!void {
        if (self.prot == .executable) return;
        if (!is_posix_jit) return error.UnsupportedPlatform;
        syncIcache(self.mem.ptr, self.cursor);
        if (!protectPages(self.mem.ptr, self.mem.len, .{ .READ = true, .EXEC = true })) return error.ProtectFailed;
        self.prot = .executable;
        self.seal_count += 1;
    }

    /// Copy `code` into the writable arena at a 16-byte aligned address.
    pub fn emit(self: *Arena, code: []const u8) Error![]const u8 {
        if (self.prot != .writable) return error.NotWritable;
        const start = std.mem.alignForward(usize, self.cursor, code_align);
        if (start > self.mem.len or code.len > self.mem.len - start) return error.ArenaFull;
        const dst = self.mem[start..][0..code.len];
        @memcpy(dst, code);
        self.cursor = start + code.len;
        return dst;
    }

    /// Reclaim the entire code cache and advance the arena generation.
    pub fn reset(self: *Arena) Error!void {
        try self.unsealWrite();
        self.cursor = 0;
        self.generation += 1;
        self.resets += 1;
    }
};

fn protectPages(ptr: [*]align(page_size) u8, len: usize, prot: std.posix.PROT) bool {
    if (comptime builtin.os.tag == .linux) {
        return std.os.linux.errno(std.os.linux.mprotect(ptr, len, prot)) == .SUCCESS;
    }
    return std.c.mprotect(ptr, len, prot) == 0;
}

fn syncIcache(ptr: [*]const u8, len: usize) void {
    if (len == 0) return;
    if (comptime builtin.cpu.arch == .aarch64) {
        var ctr: usize = 0;
        asm volatile ("mrs %[ctr], ctr_el0"
            : [ctr] "=r" (ctr),
        );
        const dline = @as(usize, 4) << @intCast((ctr >> 16) & 0xF);
        const iline = @as(usize, 4) << @intCast(ctr & 0xF);
        const start = @intFromPtr(ptr);
        const end = start + len;
        var addr = start & ~(dline - 1);
        while (addr < end) : (addr += dline) {
            asm volatile ("dc cvau, %[addr]"
                :
                : [addr] "r" (addr),
                : .{ .memory = true });
        }
        asm volatile ("dsb ish" ::: .{ .memory = true });
        addr = start & ~(iline - 1);
        while (addr < end) : (addr += iline) {
            asm volatile ("ic ivau, %[addr]"
                :
                : [addr] "r" (addr),
                : .{ .memory = true });
        }
        asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
    }
}

test "arena enforces strict W^X transitions and 16-byte alignment" {
    if (!is_posix_jit) return;
    var arena = try Arena.init(8192);
    defer arena.deinit();

    try std.testing.expectEqual(@as(usize, 8192), arena.capacity());
    try std.testing.expect(!arena.isExecutable());

    const stub1 = try arena.emit(&.{ 0x90, 0xC3 });
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(stub1.ptr) & 15);
    const stub2 = try arena.emit(&.{ 0x90, 0x90, 0xC3 });
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(stub2.ptr) & 15);
    try std.testing.expectEqual(@as(usize, 19), arena.used());

    try arena.sealExec();
    try std.testing.expect(arena.isExecutable());
    try std.testing.expectError(error.NotWritable, arena.emit(&.{0xC3}));

    try arena.unsealWrite();
    try std.testing.expect(!arena.isExecutable());
    try arena.reset();
    try std.testing.expectEqual(@as(usize, 0), arena.used());
    try std.testing.expectEqual(@as(u64, 2), arena.generation);
}

test "arena executes a trivial native return stub on x86_64" {
    if (!is_posix_jit or builtin.cpu.arch != .x86_64) return;
    var arena = try Arena.init(4096);
    defer arena.deinit();

    // mov eax, 42; ret
    const code = [_]u8{ 0xB8, 42, 0, 0, 0, 0xC3 };
    const slot = try arena.emit(&code);
    try arena.sealExec();

    const Fn = *const fn () callconv(.c) u32;
    const f: Fn = @ptrCast(slot.ptr);
    try std.testing.expectEqual(@as(u32, 42), f());
}
