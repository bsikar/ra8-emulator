//! Stop-local DAP handles and views, rebuilt from Session on every request.
const std = @import("std");

const fmt = @import("inspect_fmt.zig");
const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const Sources = struct {
    context: *anyopaque,
    pathFn: *const fn (*anyopaque, []const u8, bool, []u8) anyerror![]const u8,
    checkFn: ?*const fn (*anyopaque) anyerror!void = null,
    pub fn check(self: Sources) !void {
        if (self.checkFn) |check_fn| try check_fn(self.context);
    }
};
pub const Target = struct {
    session: *session.api.Session,
    images: [2]?session.symbols.Image = .{ null, null },
    sources: ?Sources = null,
};
pub const Inspection = struct {
    epoch: u32 = 1,
    lines_start_at_one: bool = true,
    columns_start_at_one: bool = true,
    children: fmt.ChildPool = .{},

    pub fn invalidate(self: *Inspection) !void {
        self.children.clear();
        self.epoch = try std.math.add(u32, self.epoch, 1);
        if (self.epoch > 0x00ff_ffff) return error.HandleLimit;
    }

    pub fn thread(target: Target, args: p.Value) !session.api.Core {
        const id = try p.number(p.get(args, "threadId"));
        const core: session.api.Core = switch (id) {
            1 => .cpu0,
            2 => .cpu1,
            else => return error.UnknownThread,
        };
        if (target.session.coreInfo(core) == null) return error.UnknownThread;
        return core;
    }

    pub fn stackTrace(self: *Inspection, target: Target, args: p.Value, out: *std.Io.Writer) !void {
        const core = try thread(target, args);
        const view = try target.session.view(core);
        const image = target.images[@backingInt(core)];
        var walked: [session.unwind.limits.frames]session.unwind.Frame = undefined;
        const cfi = if (image) |loaded| session.dwarf.line.section(loaded, ".debug_frame") else &.{};
        const count = session.unwind.walk(
            cfi,
            try session.unwind.registersOf(view),
            try view.register(.psp),
            view,
            &walked,
        );
        const start = optionalNumber(args, "startFrame", 0) catch return error.InvalidArguments;
        const levels = try optionalNumber(args, "levels", 0);
        const end = if (levels == 0) count else @min(count, start +| levels);
        try out.writeAll("{\"stackFrames\":[");
        for (@min(start, count)..end) |index| {
            if (index > start) try out.writeByte(',');
            try self.writeFrame(target, core, image, index, walked[index], out);
        }
        if (target.sources) |sources| try sources.check();
        try out.print("],\"totalFrames\":{d}}}", .{count});
    }

    fn writeFrame(
        self: *Inspection,
        target: Target,
        core: session.api.Core,
        image: ?session.symbols.Image,
        index: usize,
        frame: session.unwind.Frame,
        out: *std.Io.Writer,
    ) !void {
        const pc = if (frame.exact) frame.pc else frame.pc -| 1;
        var name_buf: [32]u8 = undefined;
        const fallback = try std.fmt.bufPrint(&name_buf, "0x{X:0>8}", .{frame.pc});
        const name = frameName(image, pc, fallback);
        const place = session.dwarf.line.lookup(session.source.of(image), pc) catch null;
        try out.print("{{\"id\":{d},\"name\":", .{self.frameId(core, index)});
        try p.quote(out, name);
        try out.print(
            ",\"line\":{d},\"column\":{d},\"instructionPointerReference\":\"0x{X:0>8}\"",
            .{
                if (place) |found| found.line -| @intFromBool(!self.lines_start_at_one) else @as(u32, 0),
                @intFromBool(self.columns_start_at_one),
                frame.pc,
            },
        );
        if (place) |found| try writeFrameSource(target.sources, found.file, out);
        try out.writeByte('}');
    }

    fn frameName(image: ?session.symbols.Image, pc: u32, fallback: []const u8) []const u8 {
        const loaded = image orelse return fallback;
        if (session.symbols.inside(loaded, pc)) |symbol| return symbol.name;
        return fallback;
    }

    fn writeFrameSource(sources_opt: ?Sources, file: anytype, out: *std.Io.Writer) !void {
        var path: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&path);
        try session.source.qualifiedPath(&writer, file);
        var mapped: [4096]u8 = undefined;
        const visible = if (sources_opt) |sources| try sources.pathFn(
            sources.context,
            writer.buffered(),
            true,
            &mapped,
        ) else writer.buffered();
        try out.writeAll(",\"source\":");
        try p.quote(out, .{ .name = std.fs.path.basename(file.name), .path = visible });
    }

    pub fn scopes(self: *Inspection, target: Target, args: p.Value, out: *std.Io.Writer) !void {
        const id = try p.number(p.get(args, "frameId"));
        const frame = try self.decode(target, id);
        if (frame.index != 0) return out.writeAll("{\"scopes\":[]}");
        try out.print(
            "{{\"scopes\":[{{\"name\":\"Registers\",\"presentationHint\":\"registers\",\"vari" ++
                "ablesReference\":{d},\"expensive\":false}},{{\"name\":\"Locals\",\"presentationH" ++
                "int\":\"locals\",\"variablesReference\":{d},\"expensive\":false}},{{\"name\":" ++
                "\"System / FPU Registers\",\"presentationHint\":\"registers\",\"variablesReference" ++
                "\":{d},\"expensive\":false}}]}}",
            .{ id * 2, id * 2 + 1, fmt.sys_fpu_ref_base | id },
        );
    }

    pub fn variables(self: *Inspection, target: Target, args: p.Value, out: *std.Io.Writer) !void {
        const ref = try p.number(p.get(args, "variablesReference"));
        if (ref >= fmt.child_ref_base) {
            const entry = self.children.get(ref) orelse return error.InvalidReference;
            try out.writeAll("{\"variables\":[");
            try fmt.writeChildren(target.session, entry, out);
            try out.writeAll("]}");
            return;
        }
        if (ref >= fmt.sys_fpu_ref_base) {
            const frame = try self.decode(target, ref & ~fmt.sys_fpu_ref_base);
            if (frame.index != 0) return error.InvalidReference;
            try out.writeAll("{\"variables\":[");
            try fmt.writeSystemAndFpuRegisters(target.session, frame.core, out);
            try out.writeAll("]}");
            return;
        }
        const frame = try self.decode(target, ref / 2);
        if (frame.index != 0) return error.InvalidReference;
        try out.writeAll("{\"variables\":[");
        if (ref % 2 == 0) {
            try writeCoreRegisters(target.session, frame.core, out);
        } else {
            try self.locals(target, frame.core, out);
        }
        try out.writeAll("]}");
    }

    fn writeCoreRegisters(live: *session.api.Session, core: session.api.Core, out: *std.Io.Writer) !void {
        const names = [_]session.api.Register{
            .r0,   .r1, .r2,  .r3,  .r4,  .r5, .r6, .r7,
            .r8,   .r9, .r10, .r11, .r12, .sp, .lr, .pc,
            .xpsr,
        };
        for (names, 0..) |which, index| {
            if (index != 0) try out.writeByte(',');
            var buf: [32]u8 = undefined;
            const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{try live.register(core, which)});
            try p.quote(out, .{
                .name = @tagName(which),
                .type = "uint32",
                .value = shown,
                .variablesReference = @as(u32, 0),
            });
        }
    }

    fn locals(self: *Inspection, target: Target, core: session.api.Core, out: *std.Io.Writer) !void {
        const image = target.images[@backingInt(core)] orelse return;
        var into: [64]session.dwarf.locals.Local = undefined;
        const count = try session.dwarf.locals.inFunction(
            session.dwarf.locals.ofImage(image),
            try target.session.register(core, .pc),
            &into,
        );
        const view = try target.session.view(core);
        const regs = try session.unwind.registersOf(view);
        for (into[0..count], 0..) |local, index| {
            if (index != 0) try out.writeByte(',');
            try fmt.writeLocal(view, regs, core, local, &self.children, out);
        }
    }

    fn frameId(self: *Inspection, core: session.api.Core, index: usize) u32 {
        return self.epoch * 64 + @as(u32, @backingInt(core)) * 32 + @as(u32, @intCast(index));
    }
    const Frame = struct { core: session.api.Core, index: u32 };
    fn decode(self: *Inspection, target: Target, id: u32) !Frame {
        if (id / 64 != self.epoch) return error.InvalidReference;
        const core: session.api.Core = if (id % 64 >= 32) .cpu1 else .cpu0;
        if (target.session.coreInfo(core) == null) return error.UnknownThread;
        const view = try target.session.view(core);
        const image = target.images[@backingInt(core)];
        const cfi = if (image) |loaded| session.dwarf.line.section(loaded, ".debug_frame") else &.{};
        var frames: [32]session.unwind.Frame = undefined;
        const count = session.unwind.walk(
            cfi,
            try session.unwind.registersOf(view),
            try view.register(.psp),
            view,
            &frames,
        );
        if (id % 32 >= count) return error.InvalidReference;
        return .{ .core = core, .index = id % 32 };
    }
};

pub fn optionalNumber(args: p.Value, key: []const u8, fallback: u32) !u32 {
    const value = p.get(args, key);
    return if (value == .null) fallback else p.number(value);
}

pub fn writeThreads(target: Target, out: *std.Io.Writer) !void {
    try out.writeAll("{\"threads\":[{\"id\":1,\"name\":");
    if (!target.session.machine_desc.hasSecond()) {
        const info = target.session.coreInfo(.cpu0) orelse return error.UnknownThread;
        var buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "CPU0 ({s})", .{info.name});
        try p.quote(out, name);
        return out.writeAll("}]}");
    }
    try p.quote(out, "CPU0");
    if (target.session.hasCore(.cpu1)) {
        try out.writeAll("},{\"id\":2,\"name\":\"CPU1\"}]}");
        return;
    }
    return out.writeAll("}]}");
}
