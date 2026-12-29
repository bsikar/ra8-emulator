//! `ra8_emulator cluster`: two real boards on one lock-step timeline (RA8EMU-1599).
const std = @import("std");

const cli = @import("cli_app");
const ra8 = @import("ra8");

const elf_path = @import("test_paths").call_tree;
const cluster = cli.cluster;
const elf = ra8.board.image.elf;
const pcapng = ra8.session.lab.pcapng;

test "cluster steps two booted boards through every quantum of the requested duration" {
    const cfg = try cluster.config.parse(&.{
        "--node",        "a=" ++ elf_path,
        "--node",        "b=" ++ elf_path,
        "--link",        "uart:a:b:921600",
        "--duration-ms", "1",
        "--quantum-us",  "20",
    });
    const summary = try cluster.runner.execute(std.testing.allocator, std.testing.io, &cfg);
    try std.testing.expectEqual(@as(usize, 2), summary.nodes_booted);
    try std.testing.expectEqual(@as(u64, 50), summary.quanta_executed);
    try std.testing.expectEqual(@as(u64, 1_000_000), summary.final_ns);
}

test "cluster refuses a uart link that names an unknown or repeated node before booting" {
    const unknown = try cluster.config.parse(&.{
        "--node", "a=nonexistent-a.elf",
        "--node", "b=nonexistent-b.elf",
        "--link", "uart:a:ghost",
    });
    try std.testing.expectError(
        error.UnknownLinkNode,
        cluster.runner.execute(std.testing.allocator, std.testing.io, &unknown),
    );
    const same = try cluster.config.parse(&.{
        "--node", "a=nonexistent-a.elf",
        "--node", "b=nonexistent-b.elf",
        "--link", "uart:a:a",
    });
    try std.testing.expectError(
        error.InvalidLinkSpec,
        cluster.runner.execute(std.testing.allocator, std.testing.io, &same),
    );
}

test "cluster writes the requested waveform capture for a uart link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const vcd = try std.fs.path.join(std.testing.allocator, &.{ root, "lab.vcd" });
    defer std.testing.allocator.free(vcd);
    const cfg = try cluster.config.parse(&.{
        "--node",        "a=" ++ elf_path,
        "--node",        "b=" ++ elf_path,
        "--link",        "uart:a:b",
        "--vcd",         vcd,
        "--duration-ms", "1",
    });
    _ = try cluster.runner.execute(std.testing.allocator, std.testing.io, &cfg);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, vcd, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "a_tx") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "b_tx") != null);
}

test "E2E: 2-node cluster exchanges guest Ethernet, UART, and CAN-FD traffic with valid PCAP-NG and Sigrok .sr" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);

    const elf_a = try buildSenderElf(alloc);
    defer alloc.free(elf_a);
    const elf_b = try buildResponderElf(alloc);
    defer alloc.free(elf_b);

    const a_path = try writeTempFile(io, alloc, root, "node_a.elf", elf_a);
    defer alloc.free(a_path);
    const b_path = try writeTempFile(io, alloc, root, "node_b.elf", elf_b);
    defer alloc.free(b_path);
    const pcap_path = try std.fs.path.join(alloc, &.{ root, "cluster.pcapng" });
    defer alloc.free(pcap_path);
    const sr_path = try std.fs.path.join(alloc, &.{ root, "cluster.sr" });
    defer alloc.free(sr_path);
    const wav_path = try std.fs.path.join(alloc, &.{ root, "cluster.wav" });
    defer alloc.free(wav_path);

    const cfg = try cluster.config.parse(&.{
        "--node",        try std.fmt.allocPrint(alloc, "a={s}", .{a_path}),
        "--part",        "ra8d2",
        "--node",        try std.fmt.allocPrint(alloc, "b={s}", .{b_path}),
        "--part",        "ra8p1",
        "--link",        "eth-switch",
        "--link",        "canfd",
        "--link",        "uart:a:b:1000000",
        "--pcap",        pcap_path,
        "--sr",          sr_path,
        "--wav",         wav_path,
        "--duration-ms", "1",
        "--quantum-us",  "25",
        "--sr-rate",     "1000000",
    });
    defer {
        // Free the two temporary node spec strings built above.
        const a_spec = cfg.nodes[0].name.ptr[0 .. cfg.nodes[0].name.len + 1 + cfg.nodes[0].elf_path.len];
        const b_spec = cfg.nodes[1].name.ptr[0 .. cfg.nodes[1].name.len + 1 + cfg.nodes[1].elf_path.len];
        alloc.free(a_spec);
        alloc.free(b_spec);
    }

    const summary = try cluster.runner.execute(alloc, io, &cfg);
    try std.testing.expectEqual(@as(usize, 2), summary.nodes_booted);
    try std.testing.expect(summary.eth_delivered >= 2);
    try std.testing.expect(summary.can_delivered >= 2);
    try std.testing.expect(summary.uart_delivered >= 3);
    try std.testing.expect(summary.pcap_packets >= 4);
    try std.testing.expect(summary.logic_events > 20);
    try std.testing.expect(summary.audio_samples >= 4);

    // Verify PCAP-NG framing, Ethernet + SocketCAN IDBs, and guest payloads
    const pcap_bytes = try std.Io.Dir.cwd().readFileAlloc(io, pcap_path, alloc, .limited(256 * 1024));
    defer alloc.free(pcap_bytes);
    try verifyClusterPcapNg(pcap_bytes);

    // Verify Sigrok .sr ZIP archive integrity, metadata, and waveforms
    const sr_bytes = try std.Io.Dir.cwd().readFileAlloc(io, sr_path, alloc, .limited(2 * 1024 * 1024));
    defer alloc.free(sr_bytes);
    try verifyClusterSigrok(sr_bytes);

    // Verify WAV artifact from guest DAC output
    const wav_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wav_path, alloc, .limited(64 * 1024));
    defer alloc.free(wav_bytes);
    try std.testing.expectEqualStrings("RIFF", wav_bytes[0..4]);
    try std.testing.expectEqualStrings("WAVE", wav_bytes[8..12]);
}

test "cluster supports per-node --part and --cpu1 dual-core attachment" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const idle_elf = try buildIdleElf(alloc);
    defer alloc.free(idle_elf);
    const cpu1_elf = try buildCpu1Elf(alloc);
    defer alloc.free(cpu1_elf);

    const idle_path = try writeTempFile(io, alloc, root, "idle.elf", idle_elf);
    defer alloc.free(idle_path);
    const cpu1_path = try writeTempFile(io, alloc, root, "cpu1.elf", cpu1_elf);
    defer alloc.free(cpu1_path);

    const node_a = try std.fmt.allocPrint(alloc, "a={s}", .{idle_path});
    defer alloc.free(node_a);
    const node_b = try std.fmt.allocPrint(alloc, "b={s}", .{idle_path});
    defer alloc.free(node_b);

    const cfg = try cluster.config.parse(&.{
        "--node",        node_a,
        "--part",        "ra8d2",
        "--cpu1",        cpu1_path,
        "--node",        node_b,
        "--part",        "ra8p1",
        "--duration-ms", "1",
        "--quantum-us",  "50",
    });
    const summary = try cluster.runner.execute(alloc, io, &cfg);
    try std.testing.expectEqual(@as(usize, 2), summary.nodes_booted);
    try std.testing.expectEqual(@as(u64, 20), summary.quanta_executed);
}

fn writeTempFile(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, name: []const u8, data: []const u8) ![]u8 {
    const full = try std.fs.path.join(alloc, &.{ dir, name });
    errdefer alloc.free(full);
    const f = try std.Io.Dir.cwd().createFile(io, full, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, data);
    return full;
}

const code_base: u32 = 0x0200_0000;
const sram_base: u32 = 0x2200_1000;
const initial_sp: u32 = 0x2200_4000;
const entry_off: u32 = 0x40;

const ThumbAsm = struct {
    insns: [192]u16 = @splat(0xBF00),
    len: usize = 0,
    lits: [96]u32 = @splat(0),
    lit_count: usize = 0,
    fixups: [96]Fixup = undefined,
    fixup_count: usize = 0,

    const Fixup = struct { insn_idx: usize, lit_idx: usize, reg: u3 };

    fn emit(self: *ThumbAsm, hw: u16) void {
        self.insns[self.len] = hw;
        self.len += 1;
    }

    fn movLit(self: *ThumbAsm, reg: u3, val: u32) void {
        const lit_idx = self.lit_count;
        self.lits[lit_idx] = val;
        self.lit_count += 1;
        self.fixups[self.fixup_count] = .{ .insn_idx = self.len, .lit_idx = lit_idx, .reg = reg };
        self.fixup_count += 1;
        self.emit(0x4800 | (@as(u16, reg) << 8));
    }

    fn movImm(self: *ThumbAsm, reg: u3, imm8: u8) void {
        self.emit(0x2000 | (@as(u16, reg) << 8) | imm8);
    }

    fn strW(self: *ThumbAsm, val_reg: u3, base_reg: u3, byte_off: u32) void {
        const w: u5 = @intCast(byte_off / 4);
        self.emit(0x6000 | (@as(u16, w) << 6) | (@as(u16, base_reg) << 3) | val_reg);
    }

    fn ldrW(self: *ThumbAsm, dst_reg: u3, base_reg: u3, byte_off: u32) void {
        const w: u5 = @intCast(byte_off / 4);
        self.emit(0x6800 | (@as(u16, w) << 6) | (@as(u16, base_reg) << 3) | dst_reg);
    }

    fn storeAddrVal(self: *ThumbAsm, addr: u32, val: u32) void {
        self.movLit(0, addr);
        self.movLit(1, val);
        self.strW(1, 0, 0);
    }

    fn tst(self: *ThumbAsm, rn: u3, rm: u3) void {
        self.emit(0x4200 | (@as(u16, rm) << 3) | rn);
    }

    fn bCond(self: *ThumbAsm, cond: u4, target_idx: usize) void {
        const rel: i32 = @as(i32, @intCast(target_idx)) - @as(i32, @intCast(self.len)) - 2;
        const imm8: u8 = @bitCast(@as(i8, @intCast(rel)));
        self.emit(0xD000 | (@as(u16, cond) << 8) | imm8);
    }

    fn finalize(self: *ThumbAsm, code_seg: []u8) void {
        if ((self.len & 1) != 0) self.emit(0xBF00);
        const pool_off: usize = @as(usize, entry_off) + self.len * 2;
        for (self.fixups[0..self.fixup_count]) |fx| {
            const pc_aligned = (@as(usize, entry_off) + fx.insn_idx * 2 + 4) & ~@as(usize, 3);
            const lit_off = pool_off + fx.lit_idx * 4;
            const imm8: u8 = @intCast((lit_off - pc_aligned) / 4);
            self.insns[fx.insn_idx] = 0x4800 | (@as(u16, fx.reg) << 8) | imm8;
        }
        for (self.insns[0..self.len], 0..) |hw, i| {
            std.mem.writeInt(u16, code_seg[@as(usize, entry_off) + i * 2 ..][0..2], hw, .little);
        }
        for (self.lits[0..self.lit_count], 0..) |w, i| {
            std.mem.writeInt(u32, code_seg[pool_off + i * 4 ..][0..4], w, .little);
        }
    }
};

fn buildTwoSegElf(alloc: std.mem.Allocator, base: u32, asm_prog: *ThumbAsm, sram_init: ?[]const u8) ![]u8 {
    const code_size: usize = 0x400;
    const sram_size: u32 = if (sram_init != null) 0x200 else 0;
    const ph_count: u16 = if (sram_init != null) 2 else 1;
    const hdr_total = @sizeOf(elf.Header) + @sizeOf(elf.ProgramHeader) * ph_count;
    const out = try alloc.alloc(u8, hdr_total + code_size + @as(usize, sram_size));
    @memset(out, 0);

    const head: elf.Header = .{
        .magic = "\x7fELF".*,
        .class = 1,
        .data = 1,
        .version = 1,
        .osabi = 0,
        .abiversion = 0,
        .pad = @splat(0),
        .e_type = 2,
        .e_machine = elf.em_arm,
        .e_version = 1,
        .e_entry = (base + entry_off) | 1,
        .e_phoff = @sizeOf(elf.Header),
        .e_shoff = 0,
        .e_flags = 0x0500_0200,
        .e_ehsize = @sizeOf(elf.Header),
        .e_phentsize = @sizeOf(elf.ProgramHeader),
        .e_phnum = ph_count,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    @memcpy(out[0..@sizeOf(elf.Header)], std.mem.asBytes(&head));

    const ph0: elf.ProgramHeader = .{
        .p_type = elf.pt_load,
        .p_offset = @intCast(hdr_total),
        .p_vaddr = base,
        .p_paddr = base,
        .p_filesz = code_size,
        .p_memsz = code_size,
        .p_flags = elf.pf_x | 4,
        .p_align = 4,
    };
    @memcpy(out[@sizeOf(elf.Header)..][0..@sizeOf(elf.ProgramHeader)], std.mem.asBytes(&ph0));

    const code_seg = out[hdr_total .. hdr_total + code_size];
    std.mem.writeInt(u32, code_seg[0..4], initial_sp, .little);
    std.mem.writeInt(u32, code_seg[4..8], (base + entry_off) | 1, .little);
    std.mem.writeInt(u32, code_seg[12..16], (base + entry_off) | 1, .little);
    asm_prog.finalize(code_seg);

    if (sram_init) |ram| {
        const ph1: elf.ProgramHeader = .{
            .p_type = elf.pt_load,
            .p_offset = @intCast(hdr_total + code_size),
            .p_vaddr = sram_base,
            .p_paddr = sram_base,
            .p_filesz = sram_size,
            .p_memsz = sram_size,
            .p_flags = 6,
            .p_align = 4,
        };
        @memcpy(
            out[@sizeOf(elf.Header) + @sizeOf(elf.ProgramHeader) ..][0..@sizeOf(elf.ProgramHeader)],
            std.mem.asBytes(&ph1),
        );
        @memcpy(out[hdr_total + code_size ..][0..ram.len], ram);
    }
    return out;
}

fn buildEthSram(dst_mac: [6]u8, src_mac: [6]u8, payload: []const u8) [0x200]u8 {
    var ram: [0x200]u8 = @splat(0);
    // LINKFIX[0] -> TX chain at +0x40; LINKFIX[1] -> RX chain at +0x60
    std.mem.writeInt(u32, ram[0x04..0x08], sram_base + 0x40, .little);
    std.mem.writeInt(u32, ram[0x0C..0x10], sram_base + 0x60, .little);
    // TX desc 0: fsingle (0x80), ds=60, ptr=+0x80; TX desc 1: eos (0xF0)
    ram[0x40] = 60;
    ram[0x42] = 0x80;
    std.mem.writeInt(u32, ram[0x44..0x48], sram_base + 0x80, .little);
    ram[0x4A] = 0xF0;
    // RX desc 0: fempty (0x40), ds=256 (0x0100), ptr=+0x100; RX desc 1: eos (0xF0)
    ram[0x61] = 0x01;
    ram[0x62] = 0x40;
    std.mem.writeInt(u32, ram[0x64..0x68], sram_base + 0x100, .little);
    ram[0x6A] = 0xF0;
    // Ethernet frame at +0x80
    @memcpy(ram[0x80..0x86], &dst_mac);
    @memcpy(ram[0x86..0x8C], &src_mac);
    std.mem.writeInt(u16, ram[0x8C..0x8E], 0x0800, .big);
    @memcpy(ram[0x8E .. 0x8E + payload.len], payload);
    return ram;
}

fn emitInitPeriphs(a: *ThumbAsm) void {
    // Clear module-stop bits in MSTPCRB..E so SCI, CANFD, DAC, SSIE, and R-Switch answer the bus
    a.storeAddrVal(0x4020_3004, 0);
    a.storeAddrVal(0x4020_3008, 0);
    a.storeAddrVal(0x4020_300C, 0);
    a.storeAddrVal(0x4020_3010, 0);
    // SCI8 TE|RE
    a.storeAddrVal(0x4035_8808, 0x11);
    // CANFD0 RFDC=4 in GL_RESET, then GCTR=0, CNCTR=0, CFDRFCC0=RFDC|RFE
    a.storeAddrVal(0x4038_003C, 0x100);
    a.storeAddrVal(0x4038_0018, 0);
    a.storeAddrVal(0x4038_0004, 0);
    a.storeAddrVal(0x4038_003C, 0x101);
    // GWCA0: config -> LINKFIX base -> GWDCC[0]=TX, GWDCC[1]=RX -> operation
    a.storeAddrVal(0x403C_E000, 2);
    a.storeAddrVal(0x403C_E198, sram_base);
    a.storeAddrVal(0x403C_E400, 0x800);
    a.storeAddrVal(0x403C_E404, 0);
    a.storeAddrVal(0x403C_E000, 3);
}

fn buildSenderElf(alloc: std.mem.Allocator) ![]u8 {
    var a: ThumbAsm = .{};
    emitInitPeriphs(&a);
    // Send UART "HI" on SCI8
    a.storeAddrVal(0x4035_8804, 'H');
    a.storeAddrVal(0x4035_8804, 'I');
    // Send CAN-FD frame ID=0x123, DLC=4, FDF=1, payload="CAN!"
    a.storeAddrVal(0x4038_0604, 0x123);
    a.storeAddrVal(0x4038_0608, 0x4000_0000);
    a.storeAddrVal(0x4038_060C, 0x0000_0004);
    a.storeAddrVal(0x4038_0610, std.mem.readInt(u32, "CAN!", .little));
    a.storeAddrVal(0x4038_0070, 1);
    // Kick R-Switch Ethernet TX queue 0
    a.storeAddrVal(0x403C_E200, 1);
    // Drive GPIO P600 high, SPI0 loopback transfer, SSIE0 + DAC_B0 audio samples
    a.storeAddrVal(0x4040_00C0, 0x0001_0001);
    a.storeAddrVal(0x4035_C00C, 0x0002_0000); // SPI0 SPCR2 = SPLP2 loopback
    a.storeAddrVal(0x4035_C008, 0x0000_0001); // SPI0 SPCR = SPE
    a.storeAddrVal(0x4035_C000, 0x0000_00A5); // SPI0 SPDR TX 0xA5
    a.storeAddrVal(0x4025_D000, (1 << 19) | (1 << 9) | 2); // SSIE0 16-bit RJ TEN
    a.storeAddrVal(0x4025_D018, 0x0000_1234); // SSIE0 L sample
    a.storeAddrVal(0x4025_D018, 0x0000_5678); // SSIE0 R sample
    a.storeAddrVal(0x4023_3004, 1);
    a.storeAddrVal(0x4023_3000, 0x0FFF);
    a.storeAddrVal(0x4023_3000, 0x0000);
    a.emit(0xE7FE); // b .

    const mac_a = [_]u8{ 0x02, 0xAA, 0x00, 0x00, 0x00, 0x01 };
    const mac_b = [_]u8{ 0x02, 0xBB, 0x00, 0x00, 0x00, 0x02 };
    const ram = buildEthSram(mac_b, mac_a, "RA8-CLUSTER-ETH!");
    return try buildTwoSegElf(alloc, code_base, &a, &ram);
}

fn buildResponderElf(alloc: std.mem.Allocator) ![]u8 {
    var a: ThumbAsm = .{};
    emitInitPeriphs(&a);

    // 1. Wait for UART RX (SCI8 CSR.RDRF bit 31) and echo received byte back on TDR
    a.movLit(4, 0x4035_8800);
    a.movLit(5, 0x8000_0000);
    const uart_poll = a.len;
    a.ldrW(0, 4, 0x48); // CSR
    a.tst(0, 5);
    a.bCond(0, uart_poll); // beq uart_poll
    a.ldrW(0, 4, 0x00); // RDR
    a.strW(0, 4, 0x04); // TDR echo

    // 2. Wait for CANFD0 RX FIFO0 non-empty (CFDRFSTS0 bit 0 RFEMP == 0) and reply with ID=0x124
    a.movLit(4, 0x4038_0044);
    a.movImm(5, 1);
    const can_poll = a.len;
    a.ldrW(0, 4, 0); // CFDRFSTS0
    a.tst(0, 5);
    a.bCond(1, can_poll); // bne can_poll (while RFEMP == 1)
    a.movLit(4, 0x4038_0520);
    a.ldrW(6, 4, 12); // CFDRF0 data word 0 ("CAN!")
    a.storeAddrVal(0x4038_004C, 0xFF); // pop RX FIFO0
    a.storeAddrVal(0x4038_0604, 0x124);
    a.storeAddrVal(0x4038_0608, 0x4000_0000);
    a.storeAddrVal(0x4038_060C, 0x0000_0004);
    a.movLit(4, 0x4038_0610);
    a.strW(6, 4, 0);
    a.storeAddrVal(0x4038_0070, 1); // transmit reply

    // 3. Wait for R-Switch RX descriptor 0 DT to become fsingle (bit 23 set in word 0: 0x0080_0000)
    a.movLit(4, sram_base + 0x60);
    a.movLit(5, 0x0080_0000);
    const eth_poll = a.len;
    a.ldrW(0, 4, 0);
    a.tst(0, 5);
    a.bCond(0, eth_poll); // beq eth_poll
    a.storeAddrVal(0x403C_E200, 1); // kick reply Ethernet TX

    // 4. Signal completion on GPIO P600
    a.storeAddrVal(0x4040_00C0, 0x0001_0001);
    a.emit(0xE7FE); // b .

    const mac_a = [_]u8{ 0x02, 0xAA, 0x00, 0x00, 0x00, 0x01 };
    const mac_b = [_]u8{ 0x02, 0xBB, 0x00, 0x00, 0x00, 0x02 };
    const ram = buildEthSram(mac_a, mac_b, "RA8-ETH-REPLY!");
    return try buildTwoSegElf(alloc, code_base, &a, &ram);
}

fn buildIdleElf(alloc: std.mem.Allocator) ![]u8 {
    var a: ThumbAsm = .{};
    a.emit(0xBF00);
    a.emit(0xE7FE);
    return try buildTwoSegElf(alloc, code_base, &a, null);
}

fn buildCpu1Elf(alloc: std.mem.Allocator) ![]u8 {
    var a: ThumbAsm = .{};
    a.emit(0xBF00);
    a.emit(0xE7FE);
    return try buildTwoSegElf(alloc, 0x0208_0000, &a, null);
}

fn verifyClusterPcapNg(bytes: []const u8) !void {
    try std.testing.expect(bytes.len >= 64);
    try std.testing.expectEqual(pcapng.shb_type, std.mem.readInt(u32, bytes[0..4], .little));
    try std.testing.expectEqual(pcapng.byte_order_magic, std.mem.readInt(u32, bytes[8..12], .little));
    var saw_eth_idb = false;
    var saw_can_idb = false;
    var epb_count: usize = 0;
    var off: usize = 0;
    while (off + 12 <= bytes.len) {
        const btype = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const blen = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        try std.testing.expect(blen >= 12 and blen % 4 == 0 and off + blen <= bytes.len);
        const trailer = std.mem.readInt(u32, bytes[off + blen - 4 ..][0..4], .little);
        try std.testing.expectEqual(blen, trailer);
        if (btype == 0x0000_0001) {
            const link_type = std.mem.readInt(u16, bytes[off + 8 ..][0..2], .little);
            if (link_type == @backingInt(pcapng.LinkType.ethernet)) saw_eth_idb = true;
            if (link_type == @backingInt(pcapng.LinkType.can_socketcan)) saw_can_idb = true;
        } else if (btype == 0x0000_0006) {
            epb_count += 1;
        }
        off += blen;
    }
    try std.testing.expectEqual(bytes.len, off);
    try std.testing.expect(saw_eth_idb);
    try std.testing.expect(saw_can_idb);
    try std.testing.expect(epb_count >= 4);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "RA8-CLUSTER-ETH!") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "RA8-ETH-REPLY!") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "CAN!") != null);
}

fn verifyClusterSigrok(archive: []const u8) !void {
    try std.testing.expect(archive.len >= 64);
    try std.testing.expectEqual(@as(u32, 0x0605_4B50), std.mem.readInt(u32, archive[archive.len - 22 ..][0..4], .little));
    var saw_version = false;
    var saw_meta = false;
    var saw_logic = false;
    var pos: usize = 0;
    while (pos + 30 <= archive.len) {
        const sig = std.mem.readInt(u32, archive[pos..][0..4], .little);
        if (sig != 0x0403_4B50) break;
        const expected_crc = std.mem.readInt(u32, archive[pos + 14 ..][0..4], .little);
        const data_len = std.mem.readInt(u32, archive[pos + 18 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, archive[pos + 26 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, archive[pos + 28 ..][0..2], .little);
        const name = archive[pos + 30 ..][0..name_len];
        const data = archive[pos + 30 + name_len + extra_len ..][0..data_len];
        try std.testing.expectEqual(expected_crc, std.hash.Crc32.hash(data));
        if (std.mem.eql(u8, name, "version")) {
            try std.testing.expectEqualStrings("2\n", data);
            saw_version = true;
        } else if (std.mem.eql(u8, name, "metadata")) {
            try std.testing.expect(std.mem.indexOf(u8, data, "a_tx") != null);
            try std.testing.expect(std.mem.indexOf(u8, data, "b_tx") != null);
            try std.testing.expect(std.mem.indexOf(u8, data, "a_P06_00") != null);
            try std.testing.expect(std.mem.indexOf(u8, data, "b_P06_00") != null);
            try std.testing.expect(std.mem.indexOf(u8, data, "a_SPI0_SCK") != null);
            saw_meta = true;
        } else if (std.mem.eql(u8, name, "logic-1-1")) {
            try std.testing.expect(data.len > 0);
            saw_logic = true;
        }
        pos += 30 + name_len + extra_len + data_len;
    }
    try std.testing.expect(saw_version and saw_meta and saw_logic);
}

test "cluster bridges C6 BLE HCI frames across BleAirMedium with spec-compliant PCAP-NG LL PDU" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const esp_frame = ra8.components.esp_hosted.frame;
    const ble_air = ra8.session.lab.ble_air;
    const sci = ra8.chip.periph.sci;
    const file_ops = ra8.host.session_files.cwd(ra8.session.file_ops.Ops);

    const idle = try buildIdleElf(alloc);
    defer alloc.free(idle);

    const actors = try alloc.alloc(cluster.bridge.BoardActor, 2);
    defer alloc.free(actors);
    try actors[0].open(alloc, io, file_ops, 0, .{ .name = "a", .elf_path = "a.elf", .elf_bytes = idle });
    defer actors[0].deinit();
    try actors[1].open(alloc, io, file_ops, 1, .{ .name = "b", .elf_path = "b.elf", .elf_bytes = idle });
    defer actors[1].deinit();

    var air = ble_air.BleAirMedium.init(.{});
    defer air.deinit(alloc);
    var tap_out: std.Io.Writer.Allocating = .init(alloc);
    defer tap_out.deinit();
    var pcap_stream: pcapng.Stream = .{};
    const ble_if = try pcap_stream.addInterface(.bluetooth_le_ll, "ble0");
    var tap_ctx: BleTapCtx = .{ .stream = &pcap_stream, .writer = &tap_out.writer, .iface = ble_if };
    air.tap = .{ .context = &tap_ctx, .onBlePacketFn = BleTapCtx.onPacket };

    try actors[0].attachBle(&air);
    try actors[1].attachBle(&air);
    try air.setRole(actors[1].ble_radio.?, .scanning);

    // Clock a 1600-byte esp-hosted .hci frame (LE Set Adv Data: "BLE!") over SCI2 on Node A
    const board_a = actors[0].harness.board();
    board_a.bus.write(0x4020_3004, 4, 0); // ungate MSTPCRB
    const sci2_base = sci.win_base + 2 * sci.stride;
    board_a.serial.write(sci2_base + sci.off_ccr3, 4, sci.spi.mod.simple_spi << sci.spi.mod.shift);
    board_a.serial.write(sci2_base + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.re);

    const hci_adv = [_]u8{ 0x01, 0x08, 0x20, 5, 4, 'B', 'L', 'E', '!' };
    var spi_frame: [esp_frame.frame_size]u8 = undefined;
    try esp_frame.build(&spi_frame, .{ .interface = .hci }, &hci_adv);
    for (spi_frame) |b| {
        board_a.serial.write(sci2_base + sci.off_tdr, 4, b);
    }

    // Flush TX on Node A and pump BleAirMedium
    const drv_a = actors[0].driver();
    try drv_a.flushTxFn.?(drv_a.context, 0, 10_000);
    const delivered = try air.pump(10_000);
    try std.testing.expectEqual(@as(usize, 1), delivered);
    // Node B's C6 queue received the HCI Advertising Report and raised DATA_READY
    const board_b = actors[1].harness.board();
    try std.testing.expect(!board_b.c6.wire.queue.isEmpty());
    try std.testing.expectEqual(@as(u64, 1), pcap_stream.packets_written);
    try std.testing.expect(std.mem.indexOf(u8, tap_out.written(), "BLE!") != null);
}

const BleTapCtx = struct {
    stream: *pcapng.Stream,
    writer: *std.Io.Writer,
    iface: u32,

    fn onPacket(ctx: *anyopaque, ts_ns: u64, pkt: []const u8) !void {
        const self: *BleTapCtx = @ptrCast(@alignCast(ctx));
        try self.stream.writePacket(self.writer, self.iface, ts_ns, pkt);
    }
};
