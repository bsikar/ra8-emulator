//! Structured adversarial & deterministic fuzz regression tests covering:
//! 1. ELF loader & symbol table (`ra8.board.image.elf`, `ra8.session.symbols`)
//! 2. DWARF CFI / `.debug_info` / `.debug_line` & stack unwind (`ra8.session.{dwarf,unwind}`)
//! 3. `.ra8snap` & `.ra8bundle` parsers (`ra8.snapshot.{file,fields,sparse,bundle}`)
//! 4. `fw_rpc` wire codecs & session packed wire decoders (`ra8.rpc.*`)
const std = @import("std");

const ra8 = @import("ra8");

const backtrace_wire = ra8.rpc.backtrace_wire;
const bundle = ra8.snapshot.bundle;
const diff_wire = ra8.rpc.session.diff_wire;
const disasm_wire = ra8.rpc.session.disasm_wire;
const dwarf = ra8.session.dwarf;
const elf = ra8.board.image.elf;
const locals_wire = ra8.rpc.locals_wire;
const proto = ra8.rpc.session.rpc;
const rewind_wire = ra8.rpc.session.rewind_viewport_wire;
const rpc_lib = ra8.rpc.session.server.rpc_lib;
const snap_fields = ra8.snapshot.fields;
const snap_file = ra8.snapshot.file;
const snap_sparse = ra8.snapshot.sparse;
const symbols = ra8.session.symbols;
const unwind = ra8.session.unwind;

const gpa = std.testing.allocator;

const NullMem = struct {
    pub fn readWord(_: NullMem, _: u32) !u32 {
        return error.Unreadable;
    }
};

fn buildValidElfWithSymtab(buf: []u8, st_value: u32, st_size: u32, sh_entsize: u32) !elf.Image {
    @memset(buf, 0);
    const hdr: *align(1) elf.Header = std.mem.bytesAsValue(elf.Header, buf[0..@sizeOf(elf.Header)]);
    hdr.* = .{
        .magic = .{ 0x7f, 'E', 'L', 'F' },
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = 0x0200_0001,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 128,
        .e_flags = 0,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = 1,
        .e_shentsize = @sizeOf(symbols.SectionHeader),
        .e_shnum = 3,
        .e_shstrndx = 0,
    };
    const sh1: *align(1) symbols.SectionHeader =
        std.mem.bytesAsValue(symbols.SectionHeader, buf[128 + @sizeOf(symbols.SectionHeader) ..][0..@sizeOf(symbols.SectionHeader)]);
    sh1.* = .{
        .sh_name = 0,
        .sh_type = symbols.section_type.symtab,
        .sh_flags = 0,
        .sh_addr = 0,
        .sh_offset = 256,
        .sh_size = 32,
        .sh_link = 2,
        .sh_info = 0,
        .sh_addralign = 4,
        .sh_entsize = sh_entsize,
    };
    const sh2: *align(1) symbols.SectionHeader =
        std.mem.bytesAsValue(symbols.SectionHeader, buf[128 + 2 * @sizeOf(symbols.SectionHeader) ..][0..@sizeOf(symbols.SectionHeader)]);
    sh2.* = .{
        .sh_name = 0,
        .sh_type = 3,
        .sh_flags = 0,
        .sh_addr = 0,
        .sh_offset = 320,
        .sh_size = 8,
        .sh_link = 0,
        .sh_info = 0,
        .sh_addralign = 1,
        .sh_entsize = 0,
    };
    const sym: *align(1) symbols.Symbol = std.mem.bytesAsValue(symbols.Symbol, buf[256..][0..@sizeOf(symbols.Symbol)]);
    sym.* = .{
        .st_name = 1,
        .st_value = st_value,
        .st_size = st_size,
        .st_info = symbols.symbol_type.func,
        .st_other = 0,
        .st_shndx = 1,
    };
    @memcpy(buf[320..328], "\x00top_fn\x00");
    return elf.Image.init(buf);
}

test "fuzz_hardening ELF loader and symbol table edge cases and PRNG fuzz" {
    var buf: [512]u8 = undefined;
    // Regression: st_value + st_size crossing 0xFFFF_FFFF must not wrap inside()
    const top_img = try buildValidElfWithSymtab(&buf, 0xFFFF_FFF1, 0x20, @sizeOf(symbols.Symbol));
    const hit = symbols.inside(top_img, 0xFFFF_FFF4) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("top_fn", hit.name);
    try std.testing.expectEqual(@as(u32, 4), hit.offset);

    // Regression: huge sh_entsize must not overflow offset stepping
    const huge_ent = try buildValidElfWithSymtab(&buf, 0x0200_0101, 0x10, 0xFFFF_FFF0);
    try std.testing.expectEqual(@as(?u32, 0x0200_0101), symbols.addressOf(huge_ent, "top_fn"));
    var w = symbols.Walk.init(huge_ent);
    try std.testing.expect(w.next() != null);
    try std.testing.expect(w.next() == null);

    // Overflowing program header p_offset + p_filesz rejected cleanly
    const ph: *align(1) elf.ProgramHeader =
        std.mem.bytesAsValue(elf.ProgramHeader, buf[@sizeOf(elf.Header)..][0..@sizeOf(elf.ProgramHeader)]);
    ph.* = .{
        .p_type = elf.pt_load,
        .p_offset = 0xFFFF_FFF0,
        .p_vaddr = 0x0200_0000,
        .p_paddr = 0x0200_0000,
        .p_filesz = 0x20,
        .p_memsz = 0x20,
        .p_flags = elf.pf_x,
        .p_align = 4,
    };
    try std.testing.expectEqual(@as(?elf.Segment, null), huge_ent.loadSegment(0));

    // 256 deterministic PRNG-mutated ELF images: zero panics
    var prng = std.Random.DefaultPrng.init(0xE1F0_1505);
    const rand = prng.random();
    var fuzz_buf: [384]u8 = undefined;
    for (0..256) |iter| {
        const n = 52 + (iter % (fuzz_buf.len - 52));
        rand.bytes(fuzz_buf[0..n]);
        @memcpy(fuzz_buf[0..6], "\x7fELF\x01\x01");
        std.mem.writeInt(u16, fuzz_buf[18..20], elf.em_arm, .little);
        if (elf.Image.init(fuzz_buf[0..n])) |img| {
            _ = img.vectorBase();
            _ = img.loadSegment(0);
            _ = symbols.addressOf(img, "main");
            _ = symbols.inside(img, 0x0200_0000);
        } else |_| {}
    }
}

test "fuzz_hardening DWARF CFI overflow, DW_FORM_indirect cycle, and unwind PRNG fuzz" {
    // Regression #1: DW_CFA_offset (0x8e) with ULEB >= 2^63 must return Unsupported, never panic
    var cfi = std.Io.Writer.Allocating.init(gpa);
    defer cfi.deinit();
    const cie_body = [_]u8{ 0xff, 0xff, 0xff, 0xff, 4, 0, 4, 0, 0x02, 0x7c, 0x0e };
    try cfi.writer.writeInt(u32, cie_body.len, .little);
    try cfi.writer.writeAll(&cie_body);
    // FDE covering 0x1000..0x1020 with DW_CFA_offset r14, uleb=0x8000_0000_0000_0000 (10 bytes)
    const bad_prog = [_]u8{ 0x8e, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 };
    try cfi.writer.writeInt(u32, 12 + bad_prog.len, .little);
    try cfi.writer.writeInt(u32, 0, .little);
    try cfi.writer.writeInt(u32, 0x1000, .little);
    try cfi.writer.writeInt(u32, 0x20, .little);
    try cfi.writer.writeAll(&bad_prog);
    const fde = (try dwarf.frame.find(cfi.written(), 0x1004)) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Unsupported, dwarf.frame.rowAt(fde, 0x1004));

    // Regression #2: DW_FORM_indirect self-cycle must return Unsupported, never stack-overflow
    const abbrev = [_]u8{ 0x01, 0x2e, 0x00, 0x11, 0x16, 0x00, 0x00, 0x00 };
    var info_buf = std.Io.Writer.Allocating.init(gpa);
    defer info_buf.deinit();
    const indirect_chain: [32]u8 = @splat(0x16);
    try info_buf.writer.writeInt(u32, 7 + 1 + indirect_chain.len, .little);
    try info_buf.writer.writeInt(u16, 4, .little);
    try info_buf.writer.writeInt(u32, 0, .little);
    try info_buf.writer.writeByte(4);
    try info_buf.writer.writeByte(1);
    try info_buf.writer.writeAll(&indirect_chain);
    try std.testing.expectError(
        error.Unsupported,
        dwarf.info.containing(.{ .info = info_buf.written(), .abbrev = &abbrev }, 0x1000),
    );

    // 256 deterministic PRNG-mutated DWARF frame/info/line buffers: zero panics
    var prng = std.Random.DefaultPrng.init(0xD4AF_1505);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    var frames: [8]unwind.Frame = undefined;
    var regs: unwind.Registers = @splat(0);
    regs[15] = 0x1004;
    var rejected: usize = 0;
    for (0..256) |iter| {
        const n = 1 + (iter % buf.len);
        rand.bytes(buf[0..n]);
        if (dwarf.frame.find(buf[0..n], 0x1004)) |opt| {
            if (opt) |found| {
                _ = dwarf.frame.rowAt(found, 0x1004) catch {
                    rejected += 1;
                };
            }
        } else |_| {
            rejected += 1;
        }
        _ = unwind.walk(buf[0..n], regs, 0x2000_0000, NullMem{}, &frames);
        _ = dwarf.info.containing(.{ .info = buf[0..n], .abbrev = buf[0..n] }, 0x1004) catch {
            rejected += 1;
        };
        _ = dwarf.line.lookup(.{ .line = buf[0..n] }, 0x1004) catch {
            rejected += 1;
        };
    }
    try std.testing.expect(rejected > 0);
}

test "fuzz_hardening ra8snap, sparse.List overflow, fields, and ra8bundle adversarial fuzz" {
    // Regression #3: sparse.List(4096) with huge count returns Truncated cleanly
    var sp_bytes: [8]u8 = @splat(0);
    std.mem.writeInt(u32, sp_bytes[0..4], 0xFFFF_FFFF, .little);
    var sp_cur: snap_fields.Cursor = .{ .bytes = &sp_bytes };
    const AlwaysOk = struct {
        fn ok(_: u32) bool {
            return true;
        }
    };
    try std.testing.expectError(error.Truncated, snap_sparse.List(4096).read(&sp_cur, AlwaysOk.ok));

    // Invalid snapshot headers, duplicate sections, and bad field tags
    var bad_ver: [12]u8 = undefined;
    @memcpy(bad_ver[0..8], &snap_file.magic);
    std.mem.writeInt(u32, bad_ver[8..12], snap_file.version + 1, .little);
    try std.testing.expectError(error.BadVersion, snap_file.Reader.open(&bad_ver));

    var dup = std.Io.Writer.Allocating.init(gpa);
    defer dup.deinit();
    try snap_file.writeHeader(&dup.writer);
    try snap_file.writeSectionHeader(&dup.writer, .cpu, 0);
    try snap_file.writeSectionHeader(&dup.writer, .cpu, 0);
    try std.testing.expectError(error.DuplicateSection, snap_file.Reader.find(dup.written(), .cpu));

    var bad_bool: snap_fields.Cursor = .{ .bytes = &.{2} };
    try std.testing.expectError(error.BadValue, snap_fields.read(bool, &bad_bool));

    // 256 deterministic PRNG-mutated .ra8snap & .ra8bundle inputs: zero panics & zero leaks
    var prng = std.Random.DefaultPrng.init(0x5A90_1505);
    const rand = prng.random();
    var buf: [640]u8 = undefined;
    for (0..256) |iter| {
        const n = 1 + (iter % buf.len);
        rand.bytes(buf[0..n]);
        if (n >= 12 and iter % 2 == 0) {
            @memcpy(buf[0..8], &snap_file.magic);
            std.mem.writeInt(u32, buf[8..12], snap_file.version, .little);
        }
        if (snap_file.Reader.open(buf[0..n])) |*rdr| {
            var r = rdr.*;
            while (r.next() catch null) |_| {}
        } else |_| {}
        var input: std.Io.Reader = .fixed(buf[0..n]);
        if (bundle.reader.Reader.init(gpa, &input, .{ .total_bytes = 65_536, .file_bytes = 16_384 })) |*br| {
            var b = br.*;
            defer b.deinit();
            while (b.next() catch null) |_| {
                var sink: std.Io.Writer.Discarding = .init(&.{});
                b.copy(&sink.writer) catch break;
            }
        } else |_| {}
    }
}

test "fuzz_hardening diff_wire & rewind_viewport_wire leak fixes and fw_rpc decoder PRNG fuzz" {
    // Regression #5a: diff_wire huge count on tiny packet rejects before allocating (zero OOM)
    var huge_hdr: [64]u8 = @splat(0);
    std.mem.writeInt(u16, huge_hdr[0..2], 65_535, .little);
    try std.testing.expectError(error.Truncated, diff_wire.decode(gpa, &huge_hdr));

    // Regression #5b: diff_wire truncated mid-regs & mid-periphs must free earlier duped strings (zero leaks!)
    var full = std.Io.Writer.Allocating.init(gpa);
    defer full.deinit();
    const regs = [_]diff_wire.RegItem{
        .{ .core = 0, .name = "r0", .val_a = 1, .val_b = 2 },
        .{ .core = 0, .name = "pc", .val_a = 3, .val_b = 4 },
    };
    const periphs = [_]diff_wire.PeriphItem{
        .{ .unit = "sci0", .offset = 4, .old_val = 0, .new_val = 1, .changed_bytes = 1 },
        .{ .unit = "gpt0", .offset = 8, .old_val = 2, .new_val = 3, .changed_bytes = 4 },
    };
    try diff_wire.encode(&full.writer, &regs, &.{}, &periphs);
    const encoded = full.written();
    for (0..encoded.len) |cut| {
        if (diff_wire.decode(gpa, encoded[0..cut])) |*dec| {
            var d = dec.*;
            d.deinit(gpa);
        } else |_| {}
    }

    // Regression #6: rewind_viewport_wire invalid tag Position after valid tag name must not leak name
    var rv_buf: [rewind_wire.header_bytes + 64]u8 = @splat(0);
    var rv_w: std.Io.Writer = .fixed(&rv_buf);
    const tag_ok = [_]rewind_wire.TagItem{.{ .kind = .bookmark, .name = "leak_check", .position = .{} }};
    try rewind_wire.encode(&rv_w, .{ .tags = &tag_ok });
    var rv_mut = try gpa.dupe(u8, rv_w.buffered());
    defer gpa.free(rv_mut);
    // Corrupt the tag's Position.phase byte (invalid enum -> BadValue after name duped)
    rv_mut[rv_mut.len - 6] = 0xFE;
    try std.testing.expectError(error.BadValue, rewind_wire.decode(gpa, rv_mut));

    // 256 deterministic PRNG-mutated wire buffers across fw_rpc, disasm, locals, backtrace, diff, rewind
    var prng = std.Random.DefaultPrng.init(0xF0C0_1505);
    const rand = prng.random();
    var buf: [256]u8 = undefined;
    var rejected: usize = 0;
    for (0..256) |iter| {
        const n = 1 + (iter % buf.len);
        rand.bytes(buf[0..n]);
        _ = proto.decode(proto.Load, buf[0..n]) catch {
            rejected += 1;
        };
        _ = proto.decode(proto.ReadMemory, buf[0..n]) catch {
            rejected += 1;
        };
        _ = proto.decode(proto.StackFrame, buf[0..n]) catch {
            rejected += 1;
        };
        _ = proto.decode(proto.LocalRow, buf[0..n]) catch {
            rejected += 1;
        };
        _ = rpc_lib.frame.split(buf[0..n], 4096) catch {
            rejected += 1;
        };
        var dr: disasm_wire.Reader = .{ .rest = buf[0..n] };
        while (dr.next() catch null) |_| {}
        var lr: locals_wire.Reader = .{ .rest = buf[0..n] };
        while (lr.next() catch null) |_| {}
        var br: backtrace_wire.Reader = .{ .rest = buf[0..n] };
        while (br.next() catch null) |_| {}
        if (diff_wire.decode(gpa, buf[0..n])) |*d| {
            var owned = d.*;
            owned.deinit(gpa);
        } else |_| {
            rejected += 1;
        }
        if (rewind_wire.decode(gpa, buf[0..n])) |*v| {
            var owned = v.*;
            owned.deinit(gpa);
        } else |_| {
            rejected += 1;
        }
    }
    try std.testing.expect(rejected > 0);
}
