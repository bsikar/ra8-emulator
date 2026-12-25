//! Standalone adversarial & deterministic fuzz regression tests for untouched
//! session DWARF, history binary codecs, and RPC wire decoders (Stream C follow-up).
const std = @import("std");

const ra8 = @import("ra8");

const action_codec = ra8.session.history_action_codec;
const backtrace_wire = ra8.rpc.backtrace_wire;
const branches_codec = ra8.session.history_branches_codec;
const camera_frame = ra8.session.history_camera_frame;
const disasm_wire = ra8.rpc.session.disasm_wire;
const dwarf = ra8.session.dwarf;
const locals_wire = ra8.rpc.locals_wire;
const manifest = ra8.session.history_manifest;
const pack = ra8.session.history_pack;
const pack_index = ra8.session.history_pack_index;
const touched_pages = ra8.session.history_touched_pages;
const usbip_traffic = ra8.session.history_usbip_traffic;

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";
const gpa = std.testing.allocator;

test "wire_session_fuzz DWARF locals indirect cycle, var_loc addSigned overflow, vars ref overflow" {
    // Regression #1: locals.inFunction DW_FORM_indirect self-cycle must not stack-overflow
    const abbrev = [_]u8{ 0x01, 0x2e, 0x00, 0x03, 0x16, 0x00, 0x00, 0x00 };
    var info_buf = std.Io.Writer.Allocating.init(gpa);
    defer info_buf.deinit();
    const chain: [32]u8 = @splat(0x16);
    try info_buf.writer.writeInt(u32, 7 + 1 + chain.len, .little);
    try info_buf.writer.writeInt(u16, 4, .little);
    try info_buf.writer.writeInt(u32, 0, .little);
    try info_buf.writer.writeByte(4);
    try info_buf.writer.writeByte(1);
    try info_buf.writer.writeAll(&chain);
    var out: [4]dwarf.locals.Local = undefined;
    try std.testing.expectError(
        error.Unsupported,
        dwarf.locals.inFunction(.{ .info = info_buf.written(), .abbrev = &abbrev }, 0x1000, &out),
    );

    // Regression #2: var_loc.frameBaseAddress DW_OP_breg0 + maxInt(i64) must wrap, never panic
    var regs: ra8.session.unwind.Registers = @splat(0);
    regs[0] = 0x2000_0000;
    // DW_OP_breg0 (0x70) followed by SLEB128 for maxInt(i64) (0x7fff_ffff_ffff_ffff)
    const breg_max = [_]u8{ 0x70, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 };
    const fb = try dwarf.var_loc.frameBaseAddress(&.{}, &breg_max, regs);
    try std.testing.expectEqual(@as(u32, 0x1fff_ffff), fb);

    // Regression #3: vars.findGlobal with cu_start > 0 and DW_AT_type ref8=maxInt(u64) must not panic
    var v_info = std.Io.Writer.Allocating.init(gpa);
    defer v_info.deinit();
    // Unit 0: minimal 7-byte empty CU so Unit 1 has cu_start > 0
    try v_info.writer.writeInt(u32, 7, .little);
    try v_info.writer.writeInt(u16, 4, .little);
    try v_info.writer.writeInt(u32, 0, .little);
    try v_info.writer.writeByte(4);
    // Unit 1: DW_TAG_compile_unit (children=1) -> DW_TAG_variable with DW_AT_type = ref8(maxInt(u64))
    const v_abbrev = [_]u8{
        0x01, 0x11, 0x01, 0x00, 0x00,
        0x02, 0x34, 0x00, 0x03, 0x08,
        0x49, 0x14, 0x00, 0x00, 0x00,
    };
    const u1_dies = [_]u8{ 0x01, 0x02, 'g', 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 };
    try v_info.writer.writeInt(u32, 7 + u1_dies.len, .little);
    try v_info.writer.writeInt(u16, 4, .little);
    try v_info.writer.writeInt(u32, 0, .little);
    try v_info.writer.writeByte(4);
    try v_info.writer.writeAll(&u1_dies);
    const found = try dwarf.vars.findGlobal(.{ .info = v_info.written(), .abbrev = &v_abbrev }, "g");
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings("g", found.?.name);
}

test "wire_session_fuzz touched_pages u32 overflow, manifest OOM, camera_frame OOM, branches/pack bounds" {
    // Regression #4: touched_pages.decodeSlice count=0x2000_0000 previously panicked (u32*8 overflow) on x86_64!
    var tp_bad: [12]u8 = @splat(0);
    std.mem.writeInt(u32, tp_bad[4..8], 0x2000_0000, .little);
    try std.testing.expectError(error.Truncated, touched_pages.Touched.decodeSlice(gpa, &tp_bad));

    // Regression #5: CRC-valid manifest claiming page_count=0x1000_0000 must reject before allocating
    var man_buf: [68]u8 = @splat(0);
    @memcpy(man_buf[0..8], &manifest.magic);
    std.mem.writeInt(u32, man_buf[8..12], manifest.version, .little);
    // Position (18B) at [12..30] (all 0s is valid), checkpoint_id at [30..34], has_pic=0 at [34]
    std.mem.writeInt(u32, man_buf[35..39], 0x1000_0000, .little);
    std.mem.writeInt(u32, man_buf[64..68], Crc32c.hash(man_buf[0..64]), .little);
    try std.testing.expectError(error.Truncated, manifest.decode(gpa, &man_buf));

    // Regression #6: CRC-valid uncompressed camera_frame claiming 4 GiB raw_len on 0-byte payload rejects before resize
    var cam_buf: [22]u8 = @splat(0);
    std.mem.writeInt(u32, cam_buf[0..4], 65_535, .little);
    std.mem.writeInt(u32, cam_buf[4..8], 65_535, .little);
    cam_buf[8] = 0; // yuv422
    cam_buf[9] = 0; // uncompressed
    std.mem.writeInt(u32, cam_buf[10..14], 65_535 * 65_535, .little);
    std.mem.writeInt(u32, cam_buf[14..18], 0, .little);
    std.mem.writeInt(u32, cam_buf[18..22], Crc32c.hash(cam_buf[0..18]), .little);
    var pixels: std.ArrayList(u8) = .empty;
    defer pixels.deinit(gpa);
    try std.testing.expectError(error.BadValue, camera_frame.decode(gpa, &cam_buf, &pixels));
    try std.testing.expectEqual(@as(usize, 0), pixels.capacity);

    // Regression #7 & #8: branches_codec, pack, pack_index overflow-safe rejection
    var br_bad: [40]u8 = @splat(0);
    @memcpy(br_bad[0..8], branches_codec.header_magic);
    std.mem.writeInt(u32, br_bad[8..12], branches_codec.version, .little);
    std.mem.writeInt(u32, br_bad[12..16], 0x0500_0000, .little);
    try std.testing.expect(!branches_codec.validate(&br_bad));
    try std.testing.expect(std.meta.isError(branches_codec.decode(gpa, &br_bad)));

    var pk_bad: [32]u8 = @splat(0);
    std.mem.writeInt(u32, pk_bad[20..24], 0xFFFF_FFF0, .little);
    try std.testing.expectError(error.TruncatedPack, pack.decodeRecordFromSlice(gpa, &pk_bad));

    var pi_bad: [40]u8 = @splat(0);
    @memcpy(pi_bad[0..8], &pack_index.magic);
    std.mem.writeInt(u32, pi_bad[8..12], pack_index.version, .little);
    std.mem.writeInt(u32, pi_bad[16..20], 0x1000_0000, .little);
    try std.testing.expectError(error.TruncatedIndex, pack_index.decode(gpa, &pi_bad));
}

fn fuzzHistoryCodecs(buf: []const u8, rejected: *usize) void {
    if (touched_pages.Touched.decodeSlice(gpa, buf)) |*tp| {
        var owned = tp.*;
        owned.deinit();
    } else |_| {
        rejected.* += 1;
    }
    if (manifest.decode(gpa, buf)) |*m| {
        var owned = m.*;
        owned.deinit(gpa);
    } else |_| {
        rejected.* += 1;
    }
    var pix: std.ArrayList(u8) = .empty;
    defer pix.deinit(gpa);
    _ = camera_frame.decode(gpa, buf, &pix) catch {
        rejected.* += 1;
    };
    _ = branches_codec.validate(buf);
    if (branches_codec.decode(gpa, buf)) |*g| {
        var owned = g.*;
        owned.deinit();
    } else |_| {
        rejected.* += 1;
    }
    if (pack.decodeRecordFromSlice(gpa, buf)) |res| {
        var rec = res.record;
        rec.deinit(gpa);
    } else |_| {
        rejected.* += 1;
    }
    if (pack_index.decode(gpa, buf)) |*idx| {
        var owned = idx.*;
        owned.deinit(gpa);
    } else |_| {
        rejected.* += 1;
    }
    _ = usbip_traffic.decode(buf) catch {
        rejected.* += 1;
    };
}

fn fuzzDwarfAndWire(buf: []const u8, iter: usize, rejected: *usize) void {
    var locs: [4]dwarf.locals.Local = undefined;
    _ = dwarf.locals.inFunction(.{ .info = buf, .abbrev = buf, .str = buf }, 0x1000, &locs) catch {
        rejected.* += 1;
    };
    _ = dwarf.vars.findLocal(.{ .info = buf, .abbrev = buf, .str = buf }, 0x1000, "x") catch {
        rejected.* += 1;
    };
    _ = dwarf.vars.findGlobal(.{ .info = buf, .abbrev = buf, .str = buf }, "g") catch {
        rejected.* += 1;
    };
    _ = dwarf.var_loc.classify(0x18, buf, false, 4);
    const what_opts = [_]action_codec.What{ .register_write, .memory_write, .tap, .plug, .fault, .skip_bkpt };
    const what = what_opts[iter % what_opts.len];
    if (action_codec.decode(gpa, what, buf)) |act| {
        switch (act) {
            .restore => |b| gpa.free(b),
            .memory => |m| gpa.free(m.bytes),
            .console => |c| gpa.free(c.bytes),
            .camera => |c| gpa.free(c.spec),
            .plug => |pl| if (pl.name) |nm| gpa.free(nm),
            .load => |ld| gpa.free(ld.image),
            else => {},
        }
    } else |_| {
        rejected.* += 1;
    }
    var dr: disasm_wire.Reader = .{ .rest = buf };
    while (dr.next() catch null) |_| {}
    var lr: locals_wire.Reader = .{ .rest = buf };
    while (lr.next() catch null) |_| {}
    var br: backtrace_wire.Reader = .{ .rest = buf };
    while (br.next() catch null) |_| {}
}

test "wire_session_fuzz deterministic 256-case PRNG fuzz across history, DWARF, and RPC wire decoders" {
    var prng = std.Random.DefaultPrng.init(0x5E55_1505);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    var rejected: usize = 0;
    for (0..256) |iter| {
        const n = 1 + (iter % buf.len);
        rand.bytes(buf[0..n]);
        fuzzHistoryCodecs(buf[0..n], &rejected);
        fuzzDwarfAndWire(buf[0..n], iter, &rejected);
    }
    try std.testing.expect(rejected > 0);
}
