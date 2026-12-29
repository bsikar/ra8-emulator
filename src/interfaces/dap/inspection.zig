//! Stop-local DAP handles and views, rebuilt from Session on every request.
const std = @import("std");

const format = @import("format.zig");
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

pub const FrameState = struct {
    pc: u32,
    exact: bool = false,
    regs: session.unwind.Registers,
};

pub const ResolvedLocal = struct {
    name: []const u8,
    type_name: []const u8,
    size: u32,
    address: ?u32 = null,
    reg_value: ?u32 = null,
};

pub const Inspection = struct {
    epoch: u32 = 1,
    lines_start_at_one: bool = true,
    columns_start_at_one: bool = true,

    pub const Frame = struct { core: session.api.Core, index: u32 };

    pub fn invalidate(self: *Inspection) !void {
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
        const image = target.images[@backingInt(core)];
        var walked: [session.unwind.limits.frames]FrameState = undefined;
        const count = try walkStates(target, core, &walked);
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
        frame: FrameState,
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
        _ = try self.decode(target, id);
        try out.print(
            "{{\"scopes\":[{{\"name\":\"Registers\",\"presentationHint\":\"registers\",\"vari" ++
                "ablesReference\":{d},\"expensive\":false}},{{\"name\":\"Locals\",\"presentationH" ++
                "int\":\"locals\",\"variablesReference\":{d},\"expensive\":false}}]}}",
            .{ id * 2, id * 2 + 1 },
        );
    }

    pub fn variables(self: *Inspection, target: Target, args: p.Value, out: *std.Io.Writer) !void {
        const ref = try p.number(p.get(args, "variablesReference"));
        const frame = try self.decode(target, ref / 2);
        try out.writeAll("{\"variables\":[");
        if (ref % 2 == 0) {
            try self.writeRegisters(target, frame, out);
        } else {
            try self.writeLocals(target, frame, out);
        }
        try out.writeAll("]}");
    }

    fn writeRegisters(self: *Inspection, target: Target, frame: Frame, out: *std.Io.Writer) !void {
        if (frame.index == 0) {
            const names = [_]session.api.Register{
                .r0, .r1,  .r2,  .r3,  .r4, .r5, .r6, .r7,   .r8,
                .r9, .r10, .r11, .r12, .sp, .lr, .pc, .xpsr,
            };
            for (names, 0..) |which, index| {
                if (index != 0) try out.writeByte(',');
                try format.writeRegVar(out, @tagName(which), try target.session.register(frame.core, which));
            }
            return;
        }
        const regs = try self.frameRegisters(target, frame);
        const dwarf_names = [_][]const u8{
            "r0", "r1", "r2",  "r3",  "r4",  "r5", "r6", "r7",
            "r8", "r9", "r10", "r11", "r12", "sp", "lr", "pc",
        };
        for (dwarf_names, 0..) |name, idx| {
            if (idx != 0) try out.writeByte(',');
            try format.writeRegVar(out, name, regs[idx]);
        }
    }

    fn writeLocals(self: *Inspection, target: Target, frame: Frame, out: *std.Io.Writer) !void {
        _ = self;
        const image = target.images[@backingInt(frame.core)] orelse return;
        const state = try frameStateAt(target, frame);
        const lookup_pc = if (state.exact) state.pc else state.pc -| 1;
        const sections = session.dwarf.locals.ofImage(image);
        var into: [64]session.dwarf.locals.Local = undefined;
        const count = try session.dwarf.locals.inFunction(sections, lookup_pc, &into);
        const view = try target.session.view(frame.core);
        const frame_bytes = session.dwarf.vars.frameSection(image);
        var lookup_regs = state.regs;
        lookup_regs[15] = lookup_pc;
        for (into[0..count], 0..) |local, index| {
            if (index != 0) try out.writeByte(',');
            const resolved = resolveOneLocal(sections, frame_bytes, lookup_pc, lookup_regs, local);
            var val_buf: [160]u8 = undefined;
            const shown = formatBytes(view, resolved, &val_buf);
            try format.writeFormattedVar(out, resolved.name, resolved.type_name, shown, resolved.address);
        }
    }

    pub fn resolveLocal(
        self: *Inspection,
        target: Target,
        core: session.api.Core,
        image: session.symbols.Image,
        frame_index: u32,
        wanted: []const u8,
    ) ?ResolvedLocal {
        _ = self;
        const state = frameStateAt(target, .{ .core = core, .index = frame_index }) catch return null;
        const lookup_pc = if (state.exact) state.pc else state.pc -| 1;
        const sections = session.dwarf.locals.ofImage(image);
        var into: [64]session.dwarf.locals.Local = undefined;
        const count = session.dwarf.locals.inFunction(sections, lookup_pc, &into) catch return null;
        const frame_bytes = session.dwarf.vars.frameSection(image);
        var lookup_regs = state.regs;
        lookup_regs[15] = lookup_pc;
        for (into[0..count]) |local| {
            if (std.mem.eql(u8, local.name, wanted)) {
                return resolveOneLocal(sections, frame_bytes, lookup_pc, lookup_regs, local);
            }
        }
        return null;
    }

    pub fn frameRegisters(self: *Inspection, target: Target, frame: Frame) !session.unwind.Registers {
        _ = self;
        return (try frameStateAt(target, frame)).regs;
    }

    fn frameId(self: *Inspection, core: session.api.Core, index: usize) u32 {
        return self.epoch * 64 + @as(u32, @backingInt(core)) * 32 + @as(u32, @intCast(index));
    }

    pub fn decode(self: *Inspection, target: Target, id: u32) !Frame {
        if (id / 64 != self.epoch) return error.InvalidReference;
        const core: session.api.Core = if (id % 64 >= 32) .cpu1 else .cpu0;
        if (target.session.coreInfo(core) == null) return error.UnknownThread;
        var walked: [session.unwind.limits.frames]FrameState = undefined;
        const count = try walkStates(target, core, &walked);
        if (id % 32 >= count) return error.InvalidReference;
        return .{ .core = core, .index = id % 32 };
    }
};

fn walkStates(target: Target, core: session.api.Core, into: []FrameState) !usize {
    if (into.len == 0) return 0;
    const view = try target.session.view(core);
    const image = target.images[@backingInt(core)];
    const cfi = if (image) |loaded| session.dwarf.line.section(loaded, ".debug_frame") else &.{};
    const start = try session.unwind.registersOf(view);
    const psp = try view.register(.psp);
    into[0] = .{ .pc = start[session.unwind.limits.pc], .exact = true, .regs = start };
    var count: usize = 1;
    while (count < into.len) : (count += 1) {
        into[count] = nextFrame(cfi, into[count - 1], psp, view) orelse break;
    }
    return count;
}

fn nextFrame(cfi: []const u8, prev: FrameState, psp: u32, view: session.core_view.View) ?FrameState {
    var next = (session.unwind.caller(cfi, prev.regs, prev.exact, view) catch null) orelse return null;
    const pc_idx = session.unwind.limits.pc;
    const sp_idx = session.unwind.limits.sp;
    const exc = session.unwind.limits.exc_return;
    const exact = next[pc_idx] >= exc;
    if (exact) next = session.unwind.exception.interrupted(next[pc_idx], next, psp, view) catch return null;
    const pc = next[pc_idx] & ~@as(u32, 1);
    if (pc == 0 or pc >= exc) return null;
    if (pc == prev.regs[pc_idx] and next[sp_idx] == prev.regs[sp_idx]) return null;
    next[pc_idx] = pc;
    return .{ .pc = pc, .exact = exact, .regs = next };
}

fn frameStateAt(target: Target, frame: Inspection.Frame) !FrameState {
    var walked: [session.unwind.limits.frames]FrameState = undefined;
    const count = try walkStates(target, frame.core, &walked);
    if (frame.index >= count) return error.InvalidReference;
    return walked[frame.index];
}

fn resolveOneLocal(
    sections: session.dwarf.locals.Sections,
    frame_bytes: []const u8,
    lookup_pc: u32,
    regs: session.unwind.Registers,
    local: session.dwarf.locals.Local,
) ResolvedLocal {
    var out: ResolvedLocal = .{
        .name = local.name,
        .type_name = local.type_name,
        .size = local.size,
    };
    const where = local.where orelse return out;
    switch (where) {
        .frame => |fb_off| {
            const base = resolveFrameBase(sections, frame_bytes, lookup_pc, regs, local.name) orelse return out;
            out.address = addSigned(base, fb_off);
        },
        .in_register => |reg| {
            if (reg < regs.len) {
                const shift: u5 = if (local.size > 0 and local.size < 4) @intCast((4 - local.size) * 8) else 0;
                out.reg_value = regs[reg] & (@as(u32, std.math.maxInt(u32)) >> shift);
            }
        },
        .address => |at| out.address = at,
        .register => |reg| {
            if (reg.reg < regs.len) out.address = addSigned(regs[reg.reg], reg.offset);
        },
    }
    return out;
}

fn resolveFrameBase(
    sections: session.dwarf.locals.Sections,
    frame_bytes: []const u8,
    lookup_pc: u32,
    regs: session.unwind.Registers,
    name: []const u8,
) ?u32 {
    if (frameBaseFromDie(sections, frame_bytes, lookup_pc, regs, name)) |base| return base;
    if (cfaFallback(frame_bytes, lookup_pc, regs)) |base| return base;
    return regs[7];
}

fn frameBaseFromDie(
    sections: session.dwarf.locals.Sections,
    frame_bytes: []const u8,
    lookup_pc: u32,
    regs: session.unwind.Registers,
    name: []const u8,
) ?u32 {
    const v = (session.dwarf.vars.findLocal(sections, lookup_pc, name) catch null) orelse return null;
    return session.dwarf.vars.frameBaseAddress(frame_bytes, v.frame_base_expr, regs) catch null;
}

fn cfaFallback(frame_bytes: []const u8, lookup_pc: u32, regs: session.unwind.Registers) ?u32 {
    const fde = (session.dwarf.frame.find(frame_bytes, lookup_pc) catch null) orelse return null;
    const row = (session.dwarf.frame.rowAt(fde, lookup_pc) catch null) orelse return null;
    if (row.cfa.register >= regs.len) return null;
    return addSigned(regs[row.cfa.register], row.cfa.offset);
}

fn addSigned(base: u32, offset: i64) u32 {
    return base +% @as(u32, @truncate(@as(u64, @bitCast(offset))));
}

pub fn formatBytes(view: session.core_view.View, resolved: ResolvedLocal, buf: *[160]u8) []const u8 {
    if (resolved.reg_value) |val| {
        return std.fmt.bufPrint(buf, "0x{X:0>8}", .{val}) catch "<unavailable>";
    }
    const addr = resolved.address orelse return "<unavailable>";
    return format.formatMemoryValue(view, addr, resolved.size, buf);
}

pub const formatMemoryValue = format.formatMemoryValue;

pub fn optionalNumber(args: p.Value, key: []const u8, fallback: u32) !u32 {
    const value = p.get(args, key);
    return if (value == .null) fallback else p.number(value);
}
