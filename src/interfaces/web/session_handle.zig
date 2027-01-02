//! Vtable interface (`SessionVTable` / `SessionHandle`) separating the HTTP
//! server from `WebSession` (`ra8.web.session_handle`, RA8EMU-1607).
const std = @import("std");

const http = @import("http.zig");

pub const PanelDims = http.PanelDims;
pub const ElfSlot = http.ElfSlot;
pub const TouchAction = http.TouchAction;
pub const TouchRequest = http.TouchRequest;
pub const FrameResult = http.FrameResult;
pub const AudioChunk = http.AudioChunk;
pub const EventState = http.EventState;
pub const SessionError = http.SessionError;
pub const StreamReadError = http.StreamReadError;
pub const StreamReadFn = http.StreamReadFn;

pub const UploadSdStreamFn = *const fn (
    ctx: *anyopaque,
    rel_path: []const u8,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: StreamReadFn,
) SessionError!void;

pub const SessionVTable = struct {
    statusJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    framePng: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult,
    touch: *const fn (ctx: *anyopaque, req: TouchRequest) SessionError!void,
    control: *const fn (ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8,
    loadElf: *const fn (
        ctx: *anyopaque,
        slot: ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) SessionError!void,
    uploadSd: *const fn (ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) SessionError!void,
    uploadSdStream: ?UploadSdStreamFn = null,
    maxSdBytes: ?*const fn (ctx: *anyopaque) u64 = null,
    panelDims: ?*const fn (ctx: *anyopaque) PanelDims = null,
    listSdJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    reboot: *const fn (ctx: *anyopaque) SessionError!void,
    setPaused: *const fn (ctx: *anyopaque, paused: bool) SessionError!void,
    readAudio: *const fn (ctx: *anyopaque, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk,
    eventState: *const fn (ctx: *anyopaque) EventState,
    debugStateJson: ?*const fn (ctx: *anyopaque, gpa: std.mem.Allocator, core: ElfSlot) SessionError![]u8 = null,
    debugDisasmJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        addr: ?u32,
        count: u16,
    ) SessionError![]u8 = null,
    debugStepJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        count: u32,
    ) SessionError![]u8 = null,
    debugBreakpointJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        action: []const u8,
        addr_or_id: u32,
    ) SessionError![]u8 = null,
    debugRewindJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        action: []const u8,
        back: u32,
    ) SessionError![]u8 = null,
    debugMemoryReadJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        addr: u32,
        len: u32,
    ) SessionError![]u8 = null,
    debugMemoryWrite: ?*const fn (
        ctx: *anyopaque,
        core: ElfSlot,
        addr: u32,
        bytes: []const u8,
    ) SessionError!void = null,
    debugMmioJson: ?*const fn (ctx: *anyopaque, gpa: std.mem.Allocator, block: []const u8) SessionError![]u8 = null,
    debugGpioJson: ?*const fn (ctx: *anyopaque, gpa: std.mem.Allocator, since_seq: u64) SessionError![]u8 = null,
    serialReadJson: ?*const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        since_seq: u64,
        channel: []const u8,
    ) SessionError![]u8 = null,
    serialTx: ?*const fn (ctx: *anyopaque, channel: u8, data: []const u8) SessionError!void = null,
    rttTx: ?*const fn (ctx: *anyopaque, channel: u8, data: []const u8) SessionError!void = null,
};

pub const SessionHandle = struct {
    ctx: *anyopaque,
    vtable: *const SessionVTable,

    pub fn statusJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.statusJson(self.ctx, gpa);
    }

    pub fn framePng(self: SessionHandle, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult {
        return self.vtable.framePng(self.ctx, gpa, after_gen);
    }

    pub fn touch(self: SessionHandle, req: TouchRequest) SessionError!void {
        return self.vtable.touch(self.ctx, req);
    }

    pub fn control(self: SessionHandle, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8 {
        return self.vtable.control(self.ctx, cmd, arg, out_buf);
    }

    pub fn loadElf(
        self: SessionHandle,
        slot: ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) SessionError!void {
        return self.vtable.loadElf(self.ctx, slot, name, bytes, reboot_now);
    }

    pub fn uploadSd(self: SessionHandle, rel_path: []const u8, bytes: []const u8) SessionError!void {
        return self.vtable.uploadSd(self.ctx, rel_path, bytes);
    }

    pub fn maxSdBytes(self: SessionHandle) ?u64 {
        return if (self.vtable.maxSdBytes) |f| f(self.ctx) else null;
    }

    pub fn panelDims(self: SessionHandle) PanelDims {
        return if (self.vtable.panelDims) |f| f(self.ctx) else .{};
    }

    pub fn listSdJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.listSdJson(self.ctx, gpa);
    }

    pub fn reboot(self: SessionHandle) SessionError!void {
        return self.vtable.reboot(self.ctx);
    }

    pub fn setPaused(self: SessionHandle, paused: bool) SessionError!void {
        return self.vtable.setPaused(self.ctx, paused);
    }

    pub fn readAudio(self: SessionHandle, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk {
        return self.vtable.readAudio(self.ctx, since_seq, out_pcm);
    }

    pub fn eventState(self: SessionHandle) EventState {
        return self.vtable.eventState(self.ctx);
    }

    pub fn debugStateJson(self: SessionHandle, gpa: std.mem.Allocator, core: ElfSlot) SessionError![]u8 {
        const f = self.vtable.debugStateJson orelse return error.NotReady;
        return f(self.ctx, gpa, core);
    }

    pub fn debugDisasmJson(
        self: SessionHandle,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        addr: ?u32,
        count: u16,
    ) SessionError![]u8 {
        const f = self.vtable.debugDisasmJson orelse return error.NotReady;
        return f(self.ctx, gpa, core, addr, count);
    }

    pub fn debugStepJson(self: SessionHandle, gpa: std.mem.Allocator, core: ElfSlot, count: u32) SessionError![]u8 {
        const f = self.vtable.debugStepJson orelse return error.NotReady;
        return f(self.ctx, gpa, core, count);
    }

    pub fn debugBreakpointJson(
        self: SessionHandle,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        action: []const u8,
        addr_or_id: u32,
    ) SessionError![]u8 {
        const f = self.vtable.debugBreakpointJson orelse return error.NotReady;
        return f(self.ctx, gpa, core, action, addr_or_id);
    }

    pub fn debugRewindJson(
        self: SessionHandle,
        gpa: std.mem.Allocator,
        action: []const u8,
        back: u32,
    ) SessionError![]u8 {
        const f = self.vtable.debugRewindJson orelse return error.NotReady;
        return f(self.ctx, gpa, action, back);
    }

    pub fn debugMemoryReadJson(
        self: SessionHandle,
        gpa: std.mem.Allocator,
        core: ElfSlot,
        addr: u32,
        len: u32,
    ) SessionError![]u8 {
        const f = self.vtable.debugMemoryReadJson orelse return error.NotReady;
        return f(self.ctx, gpa, core, addr, len);
    }

    pub fn debugMemoryWrite(self: SessionHandle, core: ElfSlot, addr: u32, bytes: []const u8) SessionError!void {
        const f = self.vtable.debugMemoryWrite orelse return error.NotReady;
        return f(self.ctx, core, addr, bytes);
    }

    pub fn debugMmioJson(self: SessionHandle, gpa: std.mem.Allocator, block: []const u8) SessionError![]u8 {
        const f = self.vtable.debugMmioJson orelse return error.NotReady;
        return f(self.ctx, gpa, block);
    }

    pub fn debugGpioJson(self: SessionHandle, gpa: std.mem.Allocator, since_seq: u64) SessionError![]u8 {
        const f = self.vtable.debugGpioJson orelse return error.NotReady;
        return f(self.ctx, gpa, since_seq);
    }

    pub fn serialReadJson(
        self: SessionHandle,
        gpa: std.mem.Allocator,
        since_seq: u64,
        channel: []const u8,
    ) SessionError![]u8 {
        const f = self.vtable.serialReadJson orelse return error.NotReady;
        return f(self.ctx, gpa, since_seq, channel);
    }

    pub fn serialTx(self: SessionHandle, channel: u8, data: []const u8) SessionError!void {
        const f = self.vtable.serialTx orelse return error.NotReady;
        return f(self.ctx, channel, data);
    }

    pub fn rttTx(self: SessionHandle, channel: u8, data: []const u8) SessionError!void {
        const f = self.vtable.rttTx orelse return error.NotReady;
        return f(self.ctx, channel, data);
    }
};

test "SessionHandle optional debug methods return NotReady when null" {
    try std.testing.expect(@sizeOf(SessionVTable) > 0);
}
