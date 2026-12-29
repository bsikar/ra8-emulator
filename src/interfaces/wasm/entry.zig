//! Exported `wasm32-freestanding` C-ABI entrypoints for `ra8_emulator.wasm`
//! (RA8EMU-1445, RA8EMU-1446).
//!
//! All linear-memory buffer pointers are queried dynamically through exported
//! getters so the TypeScript WebWorker / AudioWorklet consumer never hardcodes
//! static offsets.
const builtin = @import("builtin");
const std = @import("std");

pub const abi = @import("abi.zig");
pub const events = @import("events.zig");
pub const history = @import("history.zig");
pub const io = @import("io.zig");
pub const media = @import("media.zig");
pub const proto = @import("proto.zig");
pub const proto_ext = @import("proto_ext.zig");
pub const rpc_debug = @import("rpc_debug.zig");
pub const rpc_handlers = @import("rpc_handlers.zig");
pub const rpc_info = @import("rpc_info.zig");
pub const rpc_rewind = @import("rpc_rewind.zig");
pub const runtime = @import("runtime.zig");

/// Route `std.debug` away from POSIX `Io.Threaded` on `wasm32-freestanding`.
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = if (builtin.os.tag == .freestanding)
    null
else
    std.Io.Threaded.global_single_threaded;
pub const std_options_debug_io: std.Io = if (builtin.os.tag == .freestanding)
    std.Io.failing
else
    std.Io.Threaded.global_single_threaded.io();

pub const max_alloc_bytes: u32 = @intCast(@min(runtime.max_elf_bytes, std.math.maxInt(u32)));

var active_runtime: ?*runtime.Runtime = null;
var last_error: i32 = abi.status.ok;

fn wasmAllocator() std.mem.Allocator {
    return if (builtin.target.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.page_allocator;
}

fn statusForError(err: anyerror) i32 {
    return switch (err) {
        error.OutOfMemory, error.NoSpace => abi.status.err_no_space,
        error.BadLength => abi.status.err_bad_len,
        error.Protocol => abi.status.err_protocol,
        error.NoSession => abi.status.err_no_session,
        else => abi.status.err_runtime,
    };
}

fn ensureRuntimeWith(allocator: std.mem.Allocator) ?*runtime.Runtime {
    if (active_runtime) |rt| return rt;
    active_runtime = runtime.Runtime.init(allocator) catch |err| {
        last_error = statusForError(err);
        return null;
    };
    last_error = abi.status.ok;
    return active_runtime;
}

fn ensureRuntime() ?*runtime.Runtime {
    return ensureRuntimeWith(wasmAllocator());
}

/// Returns the ABI version (`1`).
export fn ra8_wasm_abi_version() callconv(.c) u32 {
    return abi.abi_version;
}

/// Last recorded status code from an entrypoint that cannot return an `i32`
/// error directly (`ra8_wasm_init`, `ra8_wasm_alloc`, `ra8_wasm_fb_refresh`).
export fn ra8_wasm_last_error() callconv(.c) i32 {
    return last_error;
}

/// Initialize the singleton WASM runtime (idempotent). Returns `0` on success.
export fn ra8_wasm_init() callconv(.c) i32 {
    if (ensureRuntime() != null) return abi.status.ok;
    return if (last_error != abi.status.ok) last_error else abi.status.err_no_space;
}

/// Close any loaded session and reset RPC, framebuffer, and audio ring state.
export fn ra8_wasm_reset() callconv(.c) void {
    last_error = abi.status.ok;
    if (active_runtime) |rt| rt.reset();
}

/// Supply host monotonic wall time (nanoseconds) for the freestanding `std.Io` clock.
export fn ra8_wasm_set_host_time_ns(now_ns: u64) callconv(.c) void {
    if (ensureRuntime()) |rt| rt.clock.setHostTimeNs(now_ns);
}

/// Allocate `size` bytes from WASM linear memory (returns `0` on OOM, 0, or > `max_alloc_bytes`).
export fn ra8_wasm_alloc(size: u32) callconv(.c) usize {
    if (size == 0 or size > max_alloc_bytes) {
        last_error = abi.status.err_bad_len;
        return 0;
    }
    const slice = wasmAllocator().alloc(u8, size) catch |err| {
        last_error = statusForError(err);
        return 0;
    };
    last_error = abi.status.ok;
    return @intFromPtr(slice.ptr);
}

/// Free `size` bytes previously returned by `ra8_wasm_alloc`.
export fn ra8_wasm_free(ptr: usize, size: u32) callconv(.c) void {
    if (ptr == 0 or size == 0 or size > max_alloc_bytes) return;
    const raw: [*]u8 = @ptrFromInt(ptr);
    wasmAllocator().free(raw[0..size]);
}

/// Linear-memory pointer to the RPC request staging buffer (`ra8_wasm_rpc_req_cap` bytes).
export fn ra8_wasm_rpc_req_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    return @intFromPtr(rt.rpc_req.ptr);
}

/// Byte capacity of the RPC request staging buffer (`131072`).
export fn ra8_wasm_rpc_req_cap() callconv(.c) u32 {
    return abi.rpc_req_capacity;
}

/// Linear-memory pointer to the RPC response/event output buffer (`ra8_wasm_rpc_res_cap` bytes).
export fn ra8_wasm_rpc_res_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    return @intFromPtr(rt.rpc_res.ptr);
}

/// Byte capacity of the RPC response/event output buffer (`262144`).
export fn ra8_wasm_rpc_res_cap() callconv(.c) u32 {
    return abi.rpc_res_capacity;
}

/// Dispatch one framed `ra8_rpc` message stored in `rpc_req[0..req_len]`.
/// Returns byte count written to `rpc_res` (`>= 0`), or negative `abi.status`.
export fn ra8_wasm_rpc_dispatch(req_len: u32) callconv(.c) i32 {
    const rt = ensureRuntime() orelse return abi.status.err_not_initialized;
    const written = rt.dispatchFrame(req_len) catch |err| return statusForError(err);
    return @intCast(written);
}

/// Drain pending session events into `rpc_res` as contiguous `Kind.event` frames.
/// Returns byte count written to `rpc_res` (`>= 0`), or negative `abi.status`.
export fn ra8_wasm_poll_events() callconv(.c) i32 {
    const rt = ensureRuntime() orelse return abi.status.err_not_initialized;
    return @intCast(rt.pollEvents());
}

/// Advance CPU0 by `budget_instructions` (default 50,000 when 0) and refresh FB.
/// Returns `1` if budget ran to completion, `0` if stopped (break/halt/fault), `< 0` on error.
export fn ra8_wasm_tick(budget_instructions: u32) callconv(.c) i32 {
    const rt = ensureRuntime() orelse return abi.status.err_not_initialized;
    const outcome = rt.tick(budget_instructions) catch |err| return statusForError(err);
    return switch (outcome) {
        .budget_exhausted => abi.status.tick_budget,
        .stopped => abi.status.ok,
    };
}

/// Linear-memory pointer to the 32-byte `abi.FbHeader`.
export fn ra8_wasm_fb_header_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    return @intFromPtr(&rt.media.fb_header);
}

/// Linear-memory pointer to the RGBA8888 pixel buffer (`0` until display is active).
export fn ra8_wasm_fb_pixels_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    if (rt.media.fb_pixels.len == 0) return 0;
    return @intFromPtr(rt.media.fb_pixels.ptr);
}

/// Byte length of the RGBA8888 pixel buffer (`width * height * 4`).
export fn ra8_wasm_fb_pixels_len() callconv(.c) u32 {
    const rt = ensureRuntime() orelse return 0;
    return @intCast(rt.media.fb_pixels.len);
}

/// Force a framebuffer composite/capture and return the current `generation`.
/// On failure, records a negative status in `ra8_wasm_last_error()` and returns
/// the last committed generation.
export fn ra8_wasm_fb_refresh() callconv(.c) u32 {
    const rt = ensureRuntime() orelse return 0;
    if (rt.harness) |*h| {
        const gen = rt.media.refreshFramebuffer(h) catch |err| {
            last_error = statusForError(err);
            return rt.media.fb_header.generation;
        };
        last_error = abi.status.ok;
        return gen;
    }
    last_error = abi.status.ok;
    return rt.media.fb_header.generation;
}

/// Linear-memory pointer to the 32-byte `abi.AudioRingHeader`.
export fn ra8_wasm_audio_header_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    return @intFromPtr(&rt.media.audio.header);
}

/// Linear-memory pointer to the `i16` interleaved PCM sample ring (`16384` samples).
export fn ra8_wasm_audio_samples_ptr() callconv(.c) usize {
    const rt = ensureRuntime() orelse return 0;
    return @intFromPtr(&rt.media.audio.samples[0]);
}

/// Number of unread `i16` PCM samples currently available in the audio ring.
export fn ra8_wasm_audio_available() callconv(.c) u32 {
    const rt = ensureRuntime() orelse return 0;
    return rt.media.audio.available();
}

/// Advance the audio ring `read_idx` by up to `count` samples; returns samples consumed.
export fn ra8_wasm_audio_consume(count: u32) callconv(.c) u32 {
    const rt = ensureRuntime() orelse return 0;
    return rt.media.audio.consume(count);
}

test {
    std.testing.refAllDecls(@This());
}

test "exported C-ABI lifecycle, RPC handshake, and header pointers work end-to-end" {
    try std.testing.expectEqual(abi.abi_version, ra8_wasm_abi_version());
    try std.testing.expectEqual(abi.status.ok, ra8_wasm_init());
    defer {
        if (active_runtime) |rt| {
            rt.deinit();
            active_runtime = null;
        }
    }

    ra8_wasm_set_host_time_ns(999_000);
    const req_ptr: [*]u8 = @ptrFromInt(ra8_wasm_rpc_req_ptr());
    const res_ptr: [*]const u8 = @ptrFromInt(ra8_wasm_rpc_res_ptr());
    try std.testing.expectEqual(abi.rpc_req_capacity, ra8_wasm_rpc_req_cap());
    try std.testing.expectEqual(abi.rpc_res_capacity, ra8_wasm_rpc_res_cap());

    const fb_hdr: *const abi.FbHeader = @ptrFromInt(ra8_wasm_fb_header_ptr());
    const audio_hdr: *const abi.AudioRingHeader = @ptrFromInt(ra8_wasm_audio_header_ptr());
    try std.testing.expectEqual(abi.fb_magic, fb_hdr.magic);
    try std.testing.expectEqual(abi.audio_magic, audio_hdr.magic);
    try std.testing.expectEqual(@as(u32, 0), ra8_wasm_audio_available());

    const hello = try proto.rpc.frame.encode(
        proto.rpc.Hello,
        proto.rpc.Kind.hello,
        .{ .caps = proto.capabilities },
        req_ptr[0..ra8_wasm_rpc_req_cap()],
    );
    const written = ra8_wasm_rpc_dispatch(@intCast(hello.len));
    try std.testing.expect(written > 0);
    const frame = try proto.rpc.frame.split(res_ptr[0..@intCast(written)], proto.max_body);
    try std.testing.expectEqual(proto.rpc.Kind.hello, frame.kind);
    try std.testing.expectEqual(abi.status.err_no_session, ra8_wasm_tick(100));
    try std.testing.expectEqual(abi.status.ok, ra8_wasm_last_error());
}

test "WASM runtime init failure records last-error status instead of silent zero" {
    if (active_runtime) |rt| {
        rt.deinit();
        active_runtime = null;
    }
    defer {
        if (active_runtime) |rt| {
            rt.deinit();
            active_runtime = null;
        }
        last_error = abi.status.ok;
    }
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect(ensureRuntimeWith(failing.allocator()) == null);
    try std.testing.expectEqual(abi.status.err_no_space, ra8_wasm_last_error());
    ra8_wasm_reset();
    try std.testing.expectEqual(abi.status.ok, ra8_wasm_last_error());
    try std.testing.expectEqual(@as(usize, 0), ra8_wasm_alloc(0));
    try std.testing.expectEqual(abi.status.err_bad_len, ra8_wasm_last_error());
    try std.testing.expectEqual(@as(usize, 0), ra8_wasm_alloc(max_alloc_bytes + 1));
    try std.testing.expectEqual(abi.status.err_bad_len, ra8_wasm_last_error());
    try std.testing.expectEqual(@as(usize, 0), ra8_wasm_alloc(std.math.maxInt(u32)));
    try std.testing.expectEqual(abi.status.err_bad_len, ra8_wasm_last_error());
}
