//! Media, decompilation, RTOS, and console ring superpower handlers:
//! - `0x01D2` `display_snapshot`
//! - `0x01D3` `decomp_function`
//! - `0x01D4` `rtos_snapshot`
//! - `0x01D8` `uart_tail`
const std = @import("std");

const chip = @import("ra8_chip");
const ext_wire = @import("ext_wire.zig");
const handlers = @import("handlers.zig");
const png = @import("ra8_render").png;
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_lib = @import("ra8_session");
const target_model = @import("ra8_target_model");

fn appErr(comptime T: type, code_u16: u16) rpc.Outcome(T) {
    return .{ .err = @fromBackingInt(@intCast(code_u16)) };
}

/// 0x01D2: Capture the current virtual display framebuffer as PNG or RGBA8888.
pub fn displaySnapshot(
    context: *handlers.Context,
    args: ext_wire.DisplaySnapshotAsk,
) rpc.Outcome(ext_wire.DisplaySnapshotReply) {
    const sess = context.session orelse return appErr(ext_wire.DisplaySnapshotReply, proto.app_codes.no_session);
    const gpa = context.gpa orelse return appErr(ext_wire.DisplaySnapshotReply, proto.app_codes.refused);

    var frame = sess.frameRgba(gpa) catch return appErr(ext_wire.DisplaySnapshotReply, proto.app_codes.refused);
    defer frame.deinit(gpa);

    const w_u16: u16 = @intCast(@min(frame.width, std.math.maxInt(u16)));
    const h_u16: u16 = @intCast(@min(frame.height, std.math.maxInt(u16)));
    const rgba = frame.pixels;

    context.ext.display_frame_seq +%= 1;

    if (args.format == .rgba8888) {
        if (rgba.len > context.scratch.len or rgba.len > ext_wire.DisplaySnapshotReply.max_len.bytes) {
            return appErr(ext_wire.DisplaySnapshotReply, proto.app_codes.too_long);
        }
        @memcpy(context.scratch[0..rgba.len], rgba);
        return .{ .ok = .{
            .width = w_u16,
            .height = h_u16,
            .format = .rgba8888,
            .frame_seq = context.ext.display_frame_seq,
            .virtual_ns = frame.virtual_ns,
            .bytes = context.scratch[0..rgba.len],
        } };
    }

    const cap = @min(context.scratch.len, ext_wire.DisplaySnapshotReply.max_len.bytes);
    var out_w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    png.encode(gpa, &out_w, frame.width, frame.height, rgba) catch {
        return appErr(ext_wire.DisplaySnapshotReply, proto.app_codes.too_long);
    };
    return .{ .ok = .{
        .width = w_u16,
        .height = h_u16,
        .format = .png,
        .frame_seq = context.ext.display_frame_seq,
        .virtual_ns = frame.virtual_ns,
        .bytes = out_w.buffered(),
    } };
}

/// 0x01D3: Function-level CFG reconstruction and pseudocode-lite decompilation.
pub fn decompFunction(
    context: *handlers.Context,
    args: ext_wire.DecompFunctionAsk,
) rpc.Outcome(ext_wire.DecompFunctionReply) {
    const sess = context.session orelse return appErr(ext_wire.DecompFunctionReply, proto.app_codes.no_session);
    const gpa = context.gpa orelse return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused);
    const mapping = context.mapping orelse return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused);
    const img_fn = mapping.imageFn orelse return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused);
    const c = handlers.core(args.core);
    const img = img_fn(mapping.context, @backingInt(args.core)) orelse
        return appErr(ext_wire.DecompFunctionReply, proto.app_codes.no_core);

    const target_addr: u32 = if (args.symbol.len != 0)
        session_lib.symbols.addressOf(img, args.symbol) orelse
            return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused)
    else if (args.use_pc != 0)
        sess.register(c, .pc) catch return appErr(ext_wire.DecompFunctionReply, proto.app_codes.no_core)
    else
        args.address;

    const live_view: ?session_lib.core_view.View = sess.view(c) catch null;
    const profile = if (sess.coreInfo(c)) |info| info.profile else chip.core.cpu.decode.profile.Profile.m85;
    var cache = session_lib.decomp.cache.CfgCache.init(gpa, img, .{
        .live = live_view,
        .profile = profile,
    }) catch return .{ .err = .failed };
    defer cache.deinit();

    const cfg_ptr = cache.get(target_addr) catch return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused);
    const emit_ptr = cache.getEmit(target_addr) catch {
        return appErr(ext_wire.DecompFunctionReply, proto.app_codes.refused);
    };

    return formatDecompReply(context, args, cfg_ptr.blocks.len, emit_ptr);
}

fn formatDecompReply(
    context: *handlers.Context,
    args: ext_wire.DecompFunctionAsk,
    block_count: usize,
    emit_ptr: *const session_lib.decomp.emit.FunctionEmit,
) rpc.Outcome(ext_wire.DecompFunctionReply) {
    const cap = @min(context.scratch.len, 256 + 512 + ext_wire.max_text_blob);
    const name_len = @min(emit_ptr.name.len, 256);
    const sig_len = @min(emit_ptr.signature_line.len, 512);
    if (name_len + sig_len >= cap) return appErr(ext_wire.DecompFunctionReply, proto.app_codes.too_long);

    @memcpy(context.scratch[0..name_len], emit_ptr.name[0..name_len]);
    @memcpy(context.scratch[name_len .. name_len + sig_len], emit_ptr.signature_line[0..sig_len]);

    const text_cap = @min(cap - name_len - sig_len, ext_wire.max_text_blob);
    var w: std.Io.Writer = .fixed(context.scratch[name_len + sig_len ..][0..text_cap]);
    const max_lines: usize = @min(@max(args.max_lines, 1), 512);
    var emitted: u16 = 0;
    var truncated: u8 = 0;

    for (emit_ptr.lines) |line| {
        if (emitted >= max_lines) {
            truncated = 1;
            break;
        }
        if (line.is_block_leader and line.label.len != 0) {
            w.print("{s}:\n", .{line.label}) catch {
                truncated = 1;
                break;
            };
        }
        w.print("  0x{x:0>8}: {s}\n", .{ line.address, line.pseudo }) catch {
            truncated = 1;
            break;
        };
        emitted += 1;
    }

    return .{ .ok = .{
        .core = args.core,
        .entry = emit_ptr.entry,
        .block_count = @intCast(@min(block_count, std.math.maxInt(u16))),
        .line_count = emitted,
        .truncated = truncated,
        .name = context.scratch[0..name_len],
        .signature = context.scratch[name_len .. name_len + sig_len],
        .text = w.buffered(),
    } };
}

const SessionMem = struct {
    sess: *session_lib.api.Session,
    core: session_lib.api.Core,

    pub fn read(self: SessionMem, address: u32, into: []u8) bool {
        self.sess.read(self.core, address, into) catch return false;
        return true;
    }

    fn readWord(self: SessionMem, address: u32) ?u32 {
        var b: [4]u8 = undefined;
        if (!self.read(address, &b)) return null;
        return std.mem.readInt(u32, &b, .little);
    }
};

/// 0x01D4: Snapshot ThreadX threads and loaded TXM modules.
pub fn rtosSnapshot(
    context: *handlers.Context,
    args: ext_wire.RtosSnapshotAsk,
) rpc.Outcome(ext_wire.RtosSnapshotReply) {
    const sess = context.session orelse return appErr(ext_wire.RtosSnapshotReply, proto.app_codes.no_session);
    const c = handlers.core(args.core);
    if (!sess.hasCore(c)) return appErr(ext_wire.RtosSnapshotReply, proto.app_codes.no_core);

    const img: ?session_lib.symbols.Image = if (context.mapping) |m|
        if (m.imageFn) |f| f(m.context, @backingInt(args.core)) else null
    else
        null;
    const mem: SessionMem = .{ .sess = sess, .core = c };
    const cap = @min(context.scratch.len, ext_wire.max_entries_blob);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);

    var detected: u8 = 0;
    var current_thread: u32 = 0;
    var thread_count: u16 = 0;
    var module_count: u16 = 0;

    if (img) |image| {
        if (session_lib.symbols.addressOf(image, target_model.seam_symbols.tx_thread_current_ptr)) |cur_sym| {
            detected = 1;
            current_thread = mem.readWord(cur_sym) orelse 0;
        }
        if (session_lib.symbols.addressOf(image, "_tx_thread_created_ptr")) |head_sym| {
            detected = 1;
            thread_count = walkThreads(mem, head_sym, @min(args.max_threads, 64), &w);
        }
        if (session_lib.symbols.addressOf(image, session_lib.rtos_modules.modules.list_symbol)) |mod_sym| {
            module_count = walkModules(mem, mod_sym, @min(args.max_modules, 32), &w);
        }
    }

    return .{ .ok = .{
        .core = args.core,
        .rtos_detected = detected,
        .current_thread = current_thread,
        .thread_count = thread_count,
        .module_count = module_count,
        .payload = w.buffered(),
    } };
}

fn walkThreads(mem: SessionMem, head_sym: u32, max_threads: u16, w: *std.Io.Writer) u16 {
    const head = mem.readWord(head_sym) orelse return 0;
    if (head == 0) return 0;
    var cur = head;
    var count: u16 = 0;
    while (count < max_threads) {
        const sp = mem.readWord(cur +% 8) orelse break;
        const stack_start = mem.readWord(cur +% 12) orelse 0;
        const stack_end = mem.readWord(cur +% 16) orelse 0;
        const stack_size = mem.readWord(cur +% 20) orelse 0;
        const priority = mem.readWord(cur +% 44) orelse 0;
        const state = mem.readWord(cur +% 48) orelse 0;
        var name_buf: [session_lib.rtos.names.longest]u8 = undefined;
        const tname = session_lib.rtos.names.name(mem, cur, &name_buf) orelse "thread";
        w.print(
            "T 0x{x:0>8} {s} state={d} prio={d} sp=0x{x:0>8} stack=0x{x:0>8}..0x{x:0>8} size={d}\n",
            .{ cur, tname, state, priority, sp, stack_start, stack_end, stack_size },
        ) catch break;
        count += 1;
        // TX_THREAD.tx_thread_created_next sits at byte offset 136 on Cortex-M ports.
        const next_ptr = mem.readWord(cur +% 136) orelse break;
        if (next_ptr == 0 or next_ptr == head) break;
        cur = next_ptr;
    }
    return count;
}

fn walkModules(mem: SessionMem, head_sym: u32, max_modules: u16, w: *std.Io.Writer) u16 {
    var mods: [32]session_lib.rtos_modules.modules.Module = undefined;
    const cap: usize = @min(max_modules, mods.len);
    const n = session_lib.rtos_modules.modules.loaded(mem, head_sym, mods[0..cap]);
    for (mods[0..n]) |m| {
        var name_buf: [session_lib.rtos_modules.modules.longest]u8 = undefined;
        const mname = session_lib.rtos_modules.modules.name(mem, m, &name_buf) orelse "module";
        w.print(
            "M 0x{x:0>8} {s} state={s} code=0x{x:0>8}+{d} data=0x{x:0>8}+{d}\n",
            .{ m.instance, mname, m.state.text(), m.code_start, m.code_size, m.data_start, m.data_size },
        ) catch break;
    }
    return @intCast(n);
}

/// 0x01D8: Cursor-based console ring read across UART/SCI and ITM channels.
pub fn uartTail(context: *handlers.Context, args: ext_wire.UartTailAsk) rpc.Outcome(ext_wire.UartTailReply) {
    const sess = context.session orelse return appErr(ext_wire.UartTailReply, proto.app_codes.no_session);
    const ring = context.ext.console_ring orelse {
        return .{ .ok = .{ .channel = args.channel, .next_seq = args.since_seq, .dropped = 0, .bytes = "" } };
    };
    context.ext.drain(sess);
    const cap = @min(@min(args.max_bytes, ext_wire.max_console_blob), context.scratch.len);
    const res = ring.read(args.channel, args.since_seq, context.scratch[0..cap]);
    return .{ .ok = .{
        .channel = args.channel,
        .next_seq = res.next_seq,
        .dropped = res.dropped,
        .bytes = context.scratch[0..res.len],
    } };
}

test "displaySnapshot 0x01D2 preserves distinct RGB color channels for RGBA8888 and PNG" {
    const ColorPanel = struct {
        fn wait(_: *anyopaque, _: u64) anyerror!void {}
        fn gray(_: *anyopaque, alloc: std.mem.Allocator) anyerror!session_lib.display.Frame {
            const px = try alloc.alloc(u8, 2);
            @memset(px, 0x40);
            return .{ .width = 2, .height = 1, .pixels = px, .virtual_ns = 55 };
        }
        fn color(_: *anyopaque, alloc: std.mem.Allocator) anyerror!session_lib.display.RgbaFrame {
            const px = try alloc.alloc(u8, 8);
            @memcpy(px, &[_]u8{ 0xE0, 0x10, 0x20, 0xFF, 0x10, 0xC0, 0x30, 0xFF });
            return .{ .width = 2, .height = 1, .pixels = px, .virtual_ns = 55 };
        }
    };
    var dummy: u8 = 0;
    var sess: session_lib.api.Session = .{ .live = undefined };
    sess.attachDisplay(.{
        .context = &dummy,
        .waitSettledFn = ColorPanel.wait,
        .frameFn = ColorPanel.gray,
        .frameRgbaFn = ColorPanel.color,
    });
    var scratch: [4096]u8 = undefined;
    var ctx: handlers.Context = .{ .session = &sess, .scratch = &scratch, .gpa = std.testing.allocator };

    const raw = displaySnapshot(&ctx, .{ .format = .rgba8888 });
    try std.testing.expect(raw == .ok);
    try std.testing.expectEqualSlices(u8, &.{ 0xE0, 0x10, 0x20, 0xFF, 0x10, 0xC0, 0x30, 0xFF }, raw.ok.bytes);

    const encoded = displaySnapshot(&ctx, .{ .format = .png });
    try std.testing.expect(encoded == .ok);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A }, encoded.ok.bytes[0..8]);
}
