//! RV32C 16-bit compressed instruction expander (RA8EMU-1466).
//!
//! Expands every legal RV32C (Q0, Q1, Q2) halfword into its canonical 32-bit
//! RV32I encoding, returning `null` for illegal or reserved encodings so the
//! CPU raises an Illegal Instruction trap.
const std = @import("std");

/// Expand a 16-bit RV32C instruction (`(insn & 0b11) != 0b11`) to 32-bit RV32I.
pub fn expand(insn: u16) ?u32 {
    return switch (@as(u2, @truncate(insn))) {
        0b00 => expandQ0(insn),
        0b01 => expandQ1(insn),
        0b10 => expandQ2(insn),
        0b11 => null,
    };
}

fn expandQ0(insn: u16) ?u32 {
    const funct3: u3 = @truncate(insn >> 13);
    const rd_p: u5 = 8 + @as(u5, @as(u3, @truncate(insn >> 2)));
    const rs1_p: u5 = 8 + @as(u5, @as(u3, @truncate(insn >> 7)));
    return switch (funct3) {
        0b000 => { // C.ADDI4SPN: addi rd', x2, nzuimm
            const imm = bit(insn, 6, 2) | bit(insn, 5, 3) |
                bits(insn, 11, 2, 4) | bits(insn, 7, 4, 6);
            if (imm == 0) return null;
            return encI(0x13, 0, rd_p, 2, imm);
        },
        0b010 => { // C.LW: lw rd', offset(rs1')
            const imm = bit(insn, 6, 2) | bits(insn, 10, 3, 3) | bit(insn, 5, 6);
            return encI(0x03, 0b010, rd_p, rs1_p, imm);
        },
        0b110 => { // C.SW: sw rs2', offset(rs1')
            const imm = bit(insn, 6, 2) | bits(insn, 10, 3, 3) | bit(insn, 5, 6);
            return encS(0x23, 0b010, rs1_p, rd_p, imm);
        },
        else => null,
    };
}

fn expandQ1(insn: u16) ?u32 {
    const funct3: u3 = @truncate(insn >> 13);
    const rd: u5 = @truncate(insn >> 7);
    return switch (funct3) {
        0b000 => encI(0x13, 0, rd, rd, ciImm6(insn)), // C.NOP / C.ADDI
        0b001 => encJ(0x6F, 1, cjImm(insn)), // C.JAL (RV32)
        0b010 => encI(0x13, 0, rd, 0, ciImm6(insn)), // C.LI
        0b011 => expandQ1LuiOrSp(insn, rd),
        0b100 => expandQ1Alu(insn),
        0b101 => encJ(0x6F, 0, cjImm(insn)), // C.J
        0b110 => encB(0x63, 0b000, 8 + @as(u5, @as(u3, @truncate(insn >> 7))), 0, cbImm(insn)), // C.BEQZ
        0b111 => encB(0x63, 0b001, 8 + @as(u5, @as(u3, @truncate(insn >> 7))), 0, cbImm(insn)), // C.BNEZ
    };
}

fn expandQ1LuiOrSp(insn: u16, rd: u5) ?u32 {
    if (rd == 2) { // C.ADDI16SP
        const raw = bit(insn, 6, 4) | bit(insn, 2, 5) | bit(insn, 5, 6) |
            bits(insn, 3, 2, 7) | bit(insn, 12, 9);
        if (raw == 0) return null;
        return encI(0x13, 0, 2, 2, signExtend(raw, 10));
    }
    // C.LUI
    const raw = bits(insn, 2, 5, 0) | bit(insn, 12, 5);
    if (raw == 0) return null;
    const imm = signExtend(raw, 6) << 12;
    return (imm & 0xFFFF_F000) | (@as(u32, rd) << 7) | 0x37;
}

fn expandQ1Alu(insn: u16) ?u32 {
    const sub: u2 = @truncate(insn >> 10);
    const rd_p: u5 = 8 + @as(u5, @as(u3, @truncate(insn >> 7)));
    const rs2_p: u5 = 8 + @as(u5, @as(u3, @truncate(insn >> 2)));
    const shamt = bits(insn, 2, 5, 0);
    return switch (sub) {
        0b00 => if ((insn & (1 << 12)) != 0) null else encI(0x13, 0b101, rd_p, rd_p, shamt), // C.SRLI
        0b01 => if ((insn & (1 << 12)) != 0) null else encI(0x13, 0b101, rd_p, rd_p, shamt | 0x400), // C.SRAI
        0b10 => encI(0x13, 0b111, rd_p, rd_p, ciImm6(insn)), // C.ANDI
        0b11 => {
            if ((insn & (1 << 12)) != 0) return null; // reserved in RV32C
            const op: u2 = @truncate(insn >> 5);
            return switch (op) {
                0b00 => encR(0x33, 0b000, 0x20, rd_p, rd_p, rs2_p), // C.SUB
                0b01 => encR(0x33, 0b100, 0x00, rd_p, rd_p, rs2_p), // C.XOR
                0b10 => encR(0x33, 0b110, 0x00, rd_p, rd_p, rs2_p), // C.OR
                0b11 => encR(0x33, 0b111, 0x00, rd_p, rd_p, rs2_p), // C.AND
            };
        },
    };
}

fn expandQ2(insn: u16) ?u32 {
    const funct3: u3 = @truncate(insn >> 13);
    const rd: u5 = @truncate(insn >> 7);
    const rs2: u5 = @truncate(insn >> 2);
    return switch (funct3) {
        0b000 => if ((insn & (1 << 12)) != 0) null else encI(0x13, 0b001, rd, rd, bits(insn, 2, 5, 0)), // C.SLLI
        0b010 => { // C.LWSP
            if (rd == 0) return null;
            const imm = bits(insn, 4, 3, 2) | bit(insn, 12, 5) | bits(insn, 2, 2, 6);
            return encI(0x03, 0b010, rd, 2, imm);
        },
        0b100 => expandQ2Cr(insn, rd, rs2),
        0b110 => { // C.SWSP
            const imm = bits(insn, 9, 4, 2) | bits(insn, 7, 2, 6);
            return encS(0x23, 0b010, 2, rs2, imm);
        },
        else => null,
    };
}

fn expandQ2Cr(insn: u16, rd: u5, rs2: u5) ?u32 {
    const bit12 = (insn & (1 << 12)) != 0;
    if (!bit12) {
        if (rs2 == 0) {
            if (rd == 0) return null; // reserved
            return encI(0x67, 0, 0, rd, 0); // C.JR
        }
        return encR(0x33, 0, 0, rd, 0, rs2); // C.MV
    }
    if (rs2 == 0) {
        if (rd == 0) return 0x0010_0073; // C.EBREAK -> EBREAK
        return encI(0x67, 0, 1, rd, 0); // C.JALR
    }
    return encR(0x33, 0, 0, rd, rd, rs2); // C.ADD
}

fn ciImm6(insn: u16) u32 {
    const raw = bits(insn, 2, 5, 0) | bit(insn, 12, 5);
    return signExtend(raw, 6);
}

fn cjImm(insn: u16) u32 {
    const raw = bits(insn, 3, 3, 1) | bit(insn, 11, 4) | bit(insn, 2, 5) |
        bit(insn, 7, 6) | bit(insn, 6, 7) | bits(insn, 9, 2, 8) |
        bit(insn, 8, 10) | bit(insn, 12, 11);
    return signExtend(raw, 12);
}

fn cbImm(insn: u16) u32 {
    const raw = bits(insn, 3, 2, 1) | bits(insn, 10, 2, 3) | bit(insn, 2, 5) |
        bits(insn, 5, 2, 6) | bit(insn, 12, 8);
    return signExtend(raw, 9);
}

fn bit(val: u16, src: u4, dst: u5) u32 {
    return (@as(u32, (val >> src) & 1)) << dst;
}

fn bits(val: u16, src: u4, width: u4, dst: u5) u32 {
    const mask: u16 = (@as(u16, 1) << width) - 1;
    return (@as(u32, (val >> src) & mask)) << dst;
}

fn signExtend(val: u32, width: u5) u32 {
    const shift: u5 = @intCast(32 - @as(u6, width));
    const signed: i32 = @bitCast(val << shift);
    return @bitCast(signed >> shift);
}

fn encR(opcode: u7, funct3: u3, funct7: u7, rd: u5, rs1: u5, rs2: u5) u32 {
    return (@as(u32, funct7) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
        (@as(u32, funct3) << 12) | (@as(u32, rd) << 7) | opcode;
}

fn encI(opcode: u7, funct3: u3, rd: u5, rs1: u5, imm: u32) u32 {
    return ((imm & 0xFFF) << 20) | (@as(u32, rs1) << 15) |
        (@as(u32, funct3) << 12) | (@as(u32, rd) << 7) | opcode;
}

fn encS(opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm: u32) u32 {
    return (((imm >> 5) & 0x7F) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
        (@as(u32, funct3) << 12) | ((imm & 0x1F) << 7) | opcode;
}

fn encB(opcode: u7, funct3: u3, rs1: u5, rs2: u5, imm: u32) u32 {
    const b12 = (imm >> 12) & 1;
    const b11 = (imm >> 11) & 1;
    const b10_5 = (imm >> 5) & 0x3F;
    const b4_1 = (imm >> 1) & 0xF;
    return (b12 << 31) | (b10_5 << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
        (@as(u32, funct3) << 12) | (b4_1 << 8) | (b11 << 7) | opcode;
}

fn encJ(opcode: u7, rd: u5, imm: u32) u32 {
    const b20 = (imm >> 20) & 1;
    const b19_12 = (imm >> 12) & 0xFF;
    const b11 = (imm >> 11) & 1;
    const b10_1 = (imm >> 1) & 0x3FF;
    return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) | (@as(u32, rd) << 7) | opcode;
}

test "RVC expands canonical Q0, Q1, and Q2 instructions accurately" {
    // C.NOP (0x0001) -> ADDI x0, x0, 0 (0x0000_0013)
    try std.testing.expectEqual(@as(?u32, 0x0000_0013), expand(0x0001));
    // C.LI x10, 5 -> 0x4515 -> ADDI x10, x0, 5
    try std.testing.expectEqual(@as(?u32, 0x0050_0513), expand(0x4515));
    // C.EBREAK (0x9002) -> EBREAK (0x0010_0073)
    try std.testing.expectEqual(@as(?u32, 0x0010_0073), expand(0x9002));
    // C.ADD x10, x11 (0x952E) -> ADD x10, x10, x11
    try std.testing.expectEqual(@as(?u32, 0x00B5_0533), expand(0x952E));
    // C.JR x1 (0x8082) -> JALR x0, x1, 0
    try std.testing.expectEqual(@as(?u32, 0x0000_8067), expand(0x8082));
}

test "RVC rejects illegal and reserved 16-bit encodings" {
    try std.testing.expectEqual(@as(?u32, null), expand(0x0000)); // all-zero illegal
    try std.testing.expectEqual(@as(?u32, null), expand(0x4002)); // C.LWSP rd=0
    try std.testing.expectEqual(@as(?u32, null), expand(0x6101)); // C.ADDI16SP nzimm=0
    try std.testing.expectEqual(@as(?u32, null), expand(0x6501)); // C.LUI nzimm=0
    try std.testing.expectEqual(@as(?u32, null), expand(0x8002)); // C.JR rs1=0
    try std.testing.expectEqual(@as(?u32, null), expand(0x0003)); // 32-bit opcode quadrant
}

test "RVC Q0 expands C.ADDI4SPN, C.LW, C.SW and rejects reserved funct3 encodings" {
    // C.ADDI4SPN x8, x2, 4: bit6=1 (uimm[2]=1), rd'=0 (x8) -> 0x0040 -> ADDI x8, x2, 4
    try std.testing.expectEqual(@as(?u32, 0x0041_0413), expand(0x0040));
    // C.ADDI4SPN x9, x2, 1020 (all nzuimm bits set): 0x1FE4 -> ADDI x9, x2, 1020
    try std.testing.expectEqual(@as(?u32, 0x3FC1_0493), expand(0x1FE4));
    // C.LW x9, 4(x8): funct3=010, rs1'=0, rd'=1, bit6=1 -> 0x4044 -> LW x9, 4(x8)
    try std.testing.expectEqual(@as(?u32, 0x0044_2483), expand(0x4044));
    // C.SW x9, 64(x8): funct3=110, rs1'=0, rs2'=1, bit5=1 -> 0xC024 -> SW x9, 64(x8)
    try std.testing.expectEqual(@as(?u32, 0x0494_2023), expand(0xC024));

    // Reserved Q0 funct3 quadrants return null.
    try std.testing.expectEqual(@as(?u32, null), expand(0x2000));
    try std.testing.expectEqual(@as(?u32, null), expand(0x6000));
    try std.testing.expectEqual(@as(?u32, null), expand(0x8000));
    try std.testing.expectEqual(@as(?u32, null), expand(0xA000));
    try std.testing.expectEqual(@as(?u32, null), expand(0xE000));
}

test "RVC Q1 expands C.ADDI, C.JAL, C.ADDI16SP, C.LUI, C.J, C.BEQZ, and C.BNEZ" {
    // C.ADDI x1, -1: funct3=000, rd=1, imm=-1 (bit12=1, bits6:2=31) -> 0x10FD -> ADDI x1, x1, -1
    try std.testing.expectEqual(@as(?u32, 0xFFF0_8093), expand(0x10FD));
    // C.JAL +4: funct3=001, imm[2]=bit4 -> 0x2011 -> JAL x1, +4
    try std.testing.expectEqual(@as(?u32, 0x0040_00EF), expand(0x2011));
    // C.J -2: funct3=101, all imm bits set -> 0xBFFD -> JAL x0, -2
    try std.testing.expectEqual(@as(?u32, 0xFFFF_F06F), expand(0xBFFD));
    // C.ADDI16SP -16: funct3=011, rd=2, bit12=1, bits6:2=31 -> 0x717D -> ADDI x2, x2, -16
    try std.testing.expectEqual(@as(?u32, 0xFF01_0113), expand(0x717D));
    // C.LUI x3, 1: funct3=011, rd=3, imm=1 -> 0x6185 -> LUI x3, 0x1000
    try std.testing.expectEqual(@as(?u32, 0x0000_11B7), expand(0x6185));
    // C.BEQZ x8, +8: funct3=110, rs1'=0, imm[3]=bit10 -> 0xC401 -> BEQ x8, x0, +8
    try std.testing.expectEqual(@as(?u32, 0x0004_0463), expand(0xC401));
    // C.BNEZ x9, -2: funct3=111, rs1'=1, all imm bits set -> 0xFCFD -> BNE x9, x0, -2
    try std.testing.expectEqual(@as(?u32, 0xFE04_9FE3), expand(0xFCFD));
}

test "RVC Q1 ALU expands C.SRLI, C.SRAI, C.ANDI, C.SUB, C.XOR, C.OR, C.AND and rejects reserved bits" {
    // C.SRLI x8, 3 -> 0x800D -> SRLI x8, x8, 3
    try std.testing.expectEqual(@as(?u32, 0x0034_5413), expand(0x800D));
    // C.SRAI x8, 3 -> 0x840D -> SRAI x8, x8, 3
    try std.testing.expectEqual(@as(?u32, 0x4034_5413), expand(0x840D));
    // C.ANDI x8, -1 -> 0x987D -> ANDI x8, x8, -1
    try std.testing.expectEqual(@as(?u32, 0xFFF4_7413), expand(0x987D));
    // C.SUB/C.XOR/C.OR/C.AND x8, x9
    try std.testing.expectEqual(@as(?u32, 0x4094_0433), expand(0x8C05));
    try std.testing.expectEqual(@as(?u32, 0x0094_4433), expand(0x8C25));
    try std.testing.expectEqual(@as(?u32, 0x0094_6433), expand(0x8C45));
    try std.testing.expectEqual(@as(?u32, 0x0094_7433), expand(0x8C65));

    // Bit 12 set is reserved for RV32C C.SRLI, C.SRAI, and sub=0b11 ALU ops.
    try std.testing.expectEqual(@as(?u32, null), expand(0x9005));
    try std.testing.expectEqual(@as(?u32, null), expand(0x9405));
    try std.testing.expectEqual(@as(?u32, null), expand(0x9C05));
}

test "RVC Q2 expands C.SLLI, C.LWSP, C.SWSP, C.MV, C.JALR and rejects reserved encodings" {
    // C.SLLI x10, 4 -> 0x0512 -> SLLI x10, x10, 4
    try std.testing.expectEqual(@as(?u32, 0x0045_1513), expand(0x0512));
    // C.LWSP x10, 8(x2): funct3=010, rd=10, bit5=1 -> 0x4522 -> LW x10, 8(x2)
    try std.testing.expectEqual(@as(?u32, 0x0081_2503), expand(0x4522));
    // C.SWSP x10, 12(x2): funct3=110, rs2=10, uimm[3:2]=3 (bits10:9) -> 0xC62A -> SW x10, 12(x2)
    try std.testing.expectEqual(@as(?u32, 0x00A1_2623), expand(0xC62A));
    // C.MV x10, x11: funct3=100, bit12=0, rd=10, rs2=11 -> 0x852E -> ADD x10, x0, x11
    try std.testing.expectEqual(@as(?u32, 0x00B0_0533), expand(0x852E));
    // C.JALR x1: funct3=100, bit12=1, rd=1, rs2=0 -> 0x9082 -> JALR x1, x1, 0
    try std.testing.expectEqual(@as(?u32, 0x0000_80E7), expand(0x9082));

    // Reserved Q2 encodings: C.SLLI bit12=1, and funct3 in {001, 011, 101, 111}.
    try std.testing.expectEqual(@as(?u32, null), expand(0x1512));
    try std.testing.expectEqual(@as(?u32, null), expand(0x2002));
    try std.testing.expectEqual(@as(?u32, null), expand(0x6002));
    try std.testing.expectEqual(@as(?u32, null), expand(0xA002));
    try std.testing.expectEqual(@as(?u32, null), expand(0xE002));
}
