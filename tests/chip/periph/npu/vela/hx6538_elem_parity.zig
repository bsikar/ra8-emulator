//! Ethos-U55-64 silicon parity tests for elementwise (ADD, SUB, MUL with
//! rescaling and broadcast) Vela command streams captured on real Himax
//! HX6538 silicon (ID=0x10104201, CONFIG=0x00001006).
const std = @import("std");
const ra8 = @import("ra8");
const npu = ra8.chip.periph.npu;
const vela = npu.vela;

const Arena = struct {
    bytes: [8192]u8 = @splat(0xA5),
    const base: u32 = 0x1000;

    fn slot(self: *Arena, address: u32, len: usize) error{Refused}![]u8 {
        if (address < base or address - base + len > self.bytes.len) return error.Refused;
        return self.bytes[address - base ..][0..len];
    }

    pub fn read(self: *Arena, address: u32, into: []u8) error{Refused}!void {
        @memcpy(into, try self.slot(address, into.len));
    }

    pub fn write(self: *Arena, address: u32, bytes: []const u8) error{Refused}!void {
        @memcpy(try self.slot(address, bytes.len), bytes);
    }
};

const regions: vela.dma.Regions = .{ 0x1000, 0x2000, 0, 0, 0, 0, 0, 0 };

fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    return comptime blk: {
        @setEvalBranchQuota(200_000);
        var out_buf: [hex.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out_buf, hex) catch @compileError("invalid hex literal");
        break :blk out_buf;
    };
}

const Case = struct {
    stream: []const u32,
    ro: []const u8,
    ifm_base: usize,
    ifm: []const u8,
    ifm2_base: usize,
    ifm2: []const u8,
    ofm_base: usize,
    golden: []const u8,
};

fn runCase(c: Case) !void {
    var arena = Arena{};
    @memcpy(arena.bytes[0..c.ro.len], c.ro);
    @memcpy(arena.bytes[0x1000 + c.ifm_base ..][0..c.ifm.len], c.ifm);
    if (c.ifm2.len > 0) @memcpy(arena.bytes[0x1000 + c.ifm2_base ..][0..c.ifm2.len], c.ifm2);
    const result = try vela.run.run(&arena, &regions, c.stream);
    try std.testing.expectEqual(@as(u64, c.golden.len), result.elements);
    try std.testing.expectEqualSlices(u8, c.golden, arena.bytes[0x1000 + c.ofm_base ..][0..c.golden.len]);
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=340, pmccntr=782, crc32=0xb859b5d2
const add_adv_stream = [_]u32{
    0x000C4025, 0x50000032, 0x00004026, 0x00000000, 0x00324024, 0x5D1745B7,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004005, 0x00000020, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0xFFFD0109, 0x01010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x00030112, 0x00030111, 0x0003011B, 0x0003011C, 0x0003011A,
    0x00070113, 0x00004015, 0x00000020, 0x00004014, 0x00000008, 0x00004016,
    0x00000001, 0x00070118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x0001018F, 0x00004080, 0x00000080, 0x00004081, 0x00000000, 0x00004082,
    0x00000000, 0x00004083, 0x00000000, 0x0003018B, 0x0003018C, 0x0003018A,
    0x00004085, 0x00000020, 0x00004084, 0x00000008, 0x00004086, 0x00000001,
    0x00040189, 0x00010185, 0x00000180, 0x00030116, 0x00030115, 0x00070117,
    0x0010010D, 0x0010012D, 0x0004018D, 0x00000124, 0x0000012F, 0x00010006,
    0xFFFF0000,
};
const add_adv_ifm = hexBytes("6def2884f90d6ef91651a58d4b7643bca38e8cc0faafa039696450e4413749d9e051e047acde4463d50a533421d0c055" ++
    "bcb37619425219629ca36cabe5f0c300c264a83d79198a93f689d66178c704b9f115fad1fc4d4bf98be3a81f1d142d60" ++
    "45076c4128615bccb9655801611fb699225575933b1db6e87452dcbd500f5902");
const add_adv_ifm2 = hexBytes("30f521efa61e3345bd795a237e148753a87550e7c47b20841a2c67c08683e1c45d7cc03abb5b5f57f02bbc01e8839198" ++
    "9f1499ae38d20cba000ef5eaea63d69956974de048d58a035a6cf67e57adeef030c8ec89e6c2041be4cadaf0f59c02ad" ++
    "66eaed8168ba6cd728428eace28439cbbc0fb26406975035db22e0d936b26c2d");
const add_adv_ofm = hexBytes("5af630c1c1215d34df7f1eeb7f4acc239b270bd6d73af1c5485375cacac410c83b7fc850ad386972e629fa1e039598e0" ++
    "a0f1f0d54c091affd8e52fcfe946cbbb28e7150a71f280d6421eeb7f7baffada22e6f49af1fb2a16bcd1c2080bc61bf5" ++
    "6ff929c763ff7dd00263dbc91cb90db0e337021d25c61e211f43decb51d47c27");

test "HX6538 Ethos-U55-64 silicon parity: add_adv" {
    try runCase(.{
        .stream = &add_adv_stream,
        .ro = &.{},
        .ifm_base = 0x0,
        .ifm = &add_adv_ifm,
        .ifm2_base = 0x80,
        .ifm2 = &add_adv_ifm2,
        .ofm_base = 0x0,
        .golden = &add_adv_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=340, pmccntr=628, crc32=0x8b28ef73
const add_bcast_stream = [_]u32{
    0x00004025, 0x00008000, 0x00004026, 0x00008000, 0x002E4024, 0x40000000,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004005, 0x00000020, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0x00030109, 0x00010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x00030112, 0x00030111, 0x0003011B, 0x0003011C, 0x0003011A,
    0x00070113, 0x00004015, 0x00000020, 0x00004014, 0x00000008, 0x00004016,
    0x00000001, 0x00010118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x0001018F, 0x00004080, 0x00000080, 0x00004081, 0x00000000, 0x00004082,
    0x00000000, 0x00004083, 0x00000000, 0x0000018B, 0x0000018C, 0x0000018A,
    0x00004085, 0x00000008, 0x00004084, 0x00000008, 0x00004086, 0x00000001,
    0xFFFE0189, 0x00010185, 0x00030180, 0x00030116, 0x00030115, 0x00070117,
    0x0010010D, 0x0010012D, 0x0004018D, 0x00000124, 0x0000012F, 0x00010006,
    0xFFFF0000,
};
const add_bcast_ifm = hexBytes("6e0115b05832eab3dea66e24b07296e62142f2e4be99ca1af02a820bc5a71f7026e075e2130ff173ff7d359f675ed9a9" ++
    "8471f99be0db88c2ceafb9d4816e4654b042d69478aa9177d1e816dc2bf47035529bb9cceb1a767d048caafc0d4a5a8d" ++
    "003da66bf64a0862f2f0a52080c4072f2e3e736b177037969a156385ba12d725");
const add_bcast_ifm2 = hexBytes("4062093bf7ccd5dc");
const add_bcast_ofm = hexBytes("583210f628ffe0c810053c30d420b6e13153fe10dbb3d0fb1947c624debafa273422400f06eee328207020ed3016d7c3" ++
    "e26a02ebecd4afcf0809e108bc1e0e19f853f0e838bbb32a0926100c12e023094affe104f1f3262d23f7da1c030c18b5" ++
    "2150d854f70cef201a2ad72ebcc8ee0638513f54081f07b9ed3c37e0d9efd601");

test "HX6538 Ethos-U55-64 silicon parity: add_bcast" {
    try runCase(.{
        .stream = &add_bcast_stream,
        .ro = &.{},
        .ifm_base = 0x0,
        .ifm = &add_bcast_ifm,
        .ifm2_base = 0x80,
        .ifm2 = &add_bcast_ifm2,
        .ofm_base = 0x0,
        .golden = &add_bcast_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=340, pmccntr=782, crc32=0xe8983db7
const sub_adv_stream = [_]u32{
    0x000C4025, 0x50000032, 0x00004026, 0x00000000, 0x00324024, 0x5D1745B7,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004005, 0x00000020, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0x00040109, 0x02010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x00030112, 0x00030111, 0x0003011B, 0x0003011C, 0x0003011A,
    0x00070113, 0x00004015, 0x00000020, 0x00004014, 0x00000008, 0x00004016,
    0x00000001, 0x00070118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x0001018F, 0x00004080, 0x00000080, 0x00004081, 0x00000000, 0x00004082,
    0x00000000, 0x00004083, 0x00000000, 0x0003018B, 0x0003018C, 0x0003018A,
    0x00004085, 0x00000020, 0x00004084, 0x00000008, 0x00004086, 0x00000001,
    0xFFFD0189, 0x00010185, 0x00000180, 0x00030116, 0x00030115, 0x00070117,
    0x0010010D, 0x0010012D, 0x0004018D, 0x00000124, 0x0000012F, 0x00020006,
    0xFFFF0000,
};
const sub_adv_ifm = hexBytes("9e5aaa987ebe76f4f20ea9b18ff5657da130a1f0d78312ff3878661f6c056794379bf3f0edba897318cf52722c8d22fb" ++
    "fdfab61069739c18f3379d30a06ed798786ad80f85afc5c672518ade71c9b6ec8c9e758e62f4ee11cb2fe39fe2af98a9" ++
    "350815452b5af318e50bf557ad3f8e50b21a35ac898e13f358ab3eb9d9a11c6e");
const sub_adv_ifm2 = hexBytes("2c084eb3be55de8e866eca4b840977b5bcac92cf842629efff14f9b536c5c2b1c28d5aedf701652419f9403a1b1cfe9b" ++
    "dea2e2340ae901535e8bf618f2faf43b7b987c0aff4b786d2afe7e6b64c0799cdc4a5de42246217bb6fb1cfba062f5bc" ++
    "46ebf1a055700d338a6eedee29cf8937ccf4aed18f5e039e03fa47de7efdad59");
const sub_adv_ofm = hexBytes("a741a1da7cac682e30dbdca7e9f7167fdd4cf00d1d97fd0a2c51503b39216ad847eed000f9cf804609e2213b16a21c2d" ++
    "1029dbf74b61baeecf60bf1bc355ea9c227fad09aaa6a1a7433f80b927f89622bf9a2ebd3bdae7d7fe27e1be199bbce2" ++
    "09121961fb11f3fd25d9034ab447e624e21b4fdbe0850f2641c810dfadbf3d2a");

test "HX6538 Ethos-U55-64 silicon parity: sub_adv" {
    try runCase(.{
        .stream = &sub_adv_stream,
        .ro = &.{},
        .ifm_base = 0x0,
        .ifm = &sub_adv_ifm,
        .ifm2_base = 0x80,
        .ifm2 = &sub_adv_ifm2,
        .ofm_base = 0x0,
        .golden = &sub_adv_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=324, pmccntr=584, crc32=0xdbf283e3
const mul_rescaled_stream = [_]u32{
    0x00234024, 0x4A790500, 0x0001010F, 0x00004000, 0x00000000, 0x00004001,
    0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000, 0x0003010B,
    0x0003010C, 0x0003010A, 0x00070104, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0x00004006, 0x00000001, 0xFFFD0109, 0x00010105, 0x00000107,
    0x0001011F, 0x00004010, 0x00000000, 0x00004011, 0x00000000, 0x00004012,
    0x00000000, 0x00004013, 0x00000000, 0x00030112, 0x00030111, 0x0003011B,
    0x0003011C, 0x0003011A, 0x00070113, 0x00004015, 0x00000020, 0x00004014,
    0x00000008, 0x00004016, 0x00000001, 0x00070118, 0x01010114, 0x00000125,
    0xFF800126, 0x007F0127, 0x0001018F, 0x00004080, 0x00000080, 0x00004081,
    0x00000000, 0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0003018B,
    0x0003018C, 0x0003018A, 0x00004085, 0x00000020, 0x00004084, 0x00000008,
    0x00004086, 0x00000001, 0x00040189, 0x00010185, 0x00000180, 0x00030116,
    0x00030115, 0x00070117, 0x0010010D, 0x0010012D, 0x0004018D, 0x00000124,
    0x0000012F, 0x00000006, 0xFFFF0000,
};
const mul_rescaled_ifm = hexBytes("ca59583a98d8c0cd8c40a0d0cf2978a23b6ed858e88edd05a5acee8730393591a623b9934a87eba9d25b7d5760052fef" ++
    "b744f2583aadb61d4bf58c90916dd57677daa6182aa9804ae7ada4afa02c112dd57eb725017815ddcba173fd789e889a" ++
    "979645eb7b8debc1a890cbf05b61a45cccb871cf6173557b687aa3552bba9efc");
const mul_rescaled_ifm2 = hexBytes("aeacba1d22639273a7fe9e8a1481fb5694a1a4249914083933a6e7aef105cc732d491b15912ca77fe2311c350d1cea4c" ++
    "d52e2975ff0fbc32e135e0e008b4e5962024274ab6521b8dbfbb40547fa6cf4b754bce5e294c2fcec4078da10201d884" ++
    "84d05e8c1a51d1a06e4b66bbad3d56fb62d5ccaa1a7f16e12c90da1c19e1c98c");
const mul_rescaled_ofm = hexBytes("7f80803e99877f807ff87f7fec80df8080807f7159c60216807f177fe40995808566cec5808044803c7f777f270ed8e2" ++
    "7f73f87ffce77f3da4f97f7ff78034807fde984c87809e803e7f80808080e07f807f7f7f0c7f2d467bfd8007fe117f7f" ++
    "7f7f7f566c80287f8080802a807f80e8807d807f577f41807f807f542a5c7f0b");

test "HX6538 Ethos-U55-64 silicon parity: mul_rescaled" {
    try runCase(.{
        .stream = &mul_rescaled_stream,
        .ro = &.{},
        .ifm_base = 0x0,
        .ifm = &mul_rescaled_ifm,
        .ifm2_base = 0x80,
        .ifm2 = &mul_rescaled_ifm2,
        .ofm_base = 0x0,
        .golden = &mul_rescaled_ofm,
    });
}
