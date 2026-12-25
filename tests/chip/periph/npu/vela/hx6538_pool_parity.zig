//! Ethos-U55-64 silicon parity tests for elementwise MAX broadcast and
//! pooling (MAX_POOL_2D, VALID and SAME-padded AVERAGE_POOL_2D) Vela command
//! streams captured on real Himax HX6538 silicon (ID=0x10104201,
//! CONFIG=0x00001006).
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

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=324, pmccntr=496, crc32=0x26442b43
const max_bcast_stream = [_]u32{
    0x00004024, 0x00000001, 0x0001010F, 0x00004000, 0x00000000, 0x00004001,
    0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000, 0x0003010B,
    0x0003010C, 0x0003010A, 0x00070104, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0x00004006, 0x00000001, 0xFFFD0109, 0x00010105, 0x00000107,
    0x0001011F, 0x00004010, 0x00000000, 0x00004011, 0x00000000, 0x00004012,
    0x00000000, 0x00004013, 0x00000000, 0x00030112, 0x00030111, 0x0003011B,
    0x0003011C, 0x0003011A, 0x00070113, 0x00004015, 0x00000020, 0x00004014,
    0x00000008, 0x00004016, 0x00000001, 0xFFFD0118, 0x00010114, 0x00000125,
    0xFF800126, 0x007F0127, 0x0001018F, 0x00004080, 0x00000080, 0x00004081,
    0x00000000, 0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0000018B,
    0x0000018C, 0x0000018A, 0x00004085, 0x00000008, 0x00004084, 0x00000008,
    0x00004086, 0x00000001, 0xFFFD0189, 0x00010185, 0x00030180, 0x00030116,
    0x00030115, 0x00070117, 0x0010010D, 0x0010012D, 0x0004018D, 0x00000124,
    0x0000012F, 0x00040006, 0xFFFF0000,
};
const max_bcast_ifm = hexBytes("e0400e37355cdee9360c900f97ae1ed22c3b4ebbf989e05e1bb31fc06d1adabb912717763f5c829c5038569138f6217d" ++
    "84088c2e2d7b38ee08118aaf166321b827e342498c07addff3c53dfe33081622c481594c2d4b06dad44362454389b1ea" ++
    "5e8c510e170739c65c675d43af6a9a95b87cb63d813f422b0987d09421ba4425");
const max_bcast_ifm2 = hexBytes("cd8aac14cc929ee5");
const max_bcast_ofm = hexBytes("e0400e37355cdee9360cac14ccae1ee52c3b4e14f992e05e1bb31f146d1adae5cd2717763f5c9ee55038561438f6217d" ++
    "cd08ac2e2d7b38ee0811ac14166321e527e34249cc07ade5f3c53d1433081622cd8a594c2d4b06e5d44362454392b1ea" ++
    "5e8c5114170739e55c675d43cc6a9ee5cd7cb63dcc3f422b098ad01421ba4425");

test "HX6538 Ethos-U55-64 silicon parity: max_bcast" {
    try runCase(.{
        .stream = &max_bcast_stream,
        .ro = &.{},
        .ifm_base = 0x0,
        .ifm = &max_bcast_ifm,
        .ifm2_base = 0x80,
        .ifm2 = &max_bcast_ifm2,
        .ofm_base = 0x0,
        .golden = &max_bcast_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=264, pmccntr=364, crc32=0xe7b1f795
const maxpool_2x2_s2_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000020, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004005, 0x00000020, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0xFFFD0109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00010112,
    0x00010111, 0x0001011B, 0x0001011C, 0x0001011A, 0x00070113, 0x00004015,
    0x00000010, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0xFFFD0118,
    0x81010114, 0x00010121, 0x00010120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00004024, 0x00000001, 0x00010116, 0x00010115, 0x00070117,
    0x0004010D, 0x000C012D, 0x00000124, 0x0000012F, 0x00000005, 0xFFFF0000,
};
const maxpool_2x2_s2_ifm = hexBytes("f5e47b8901582b8421d8f23f4f71a1e050a83706c106dc3c1c56e0134a84b366ef775fa045e39a20c720801ddd590058" ++
    "149333212e7449067cd2b98163fe05f4338af3f8a20c9d3edeb42459c0246801736e886eac0c680657153315458604bd" ++
    "bf7230122744f180cb97c6744d76505dba53015f28985b362184b562b67dac83");
const maxpool_2x2_s2_ofm = hexBytes("21777b3f4f712b587c56372163744966337230744d76685d736e336e457d6836");

test "HX6538 Ethos-U55-64 silicon parity: maxpool_2x2_s2" {
    try runCase(.{
        .stream = &maxpool_2x2_s2_stream,
        .ro = &.{},
        .ifm_base = 0x20,
        .ifm = &maxpool_2x2_s2_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &maxpool_2x2_s2_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=264, pmccntr=386, crc32=0xbfad3cf7
const avgpool_2x2_s2_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000020, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004005, 0x00000020, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0x00000109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00010112,
    0x00010111, 0x0001011B, 0x0001011C, 0x0001011A, 0x00070113, 0x00004015,
    0x00000010, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0x00000118,
    0x81010114, 0x00010121, 0x00010120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00214024, 0x80000001, 0x00010116, 0x00010115, 0x00070117,
    0x0004010D, 0x000C012D, 0x00000124, 0x0000012F, 0x00010005, 0xFFFF0000,
};
const avgpool_2x2_s2_ifm = hexBytes("b01a385f0d758738dc679f5e8621cebff016881d32df1ed9df86f8883f2798d95565804b1f56ab2999a760c4323a1909" ++
    "998feefd2e4aafec21d937b6c24007a050ddfbb0da71750e305b9fcf075907b8866321093834af6c4a621411c1d0528d" ++
    "975e21cc183e57f49a0b28af51f98dd14f4037c728b36b1eeb005760cb7e51fb");
const avgpool_2x2_s2_ofm = hexBytes("de23ee33f94ac60ae2c1e9d61824dbcfec28f9be134018e303413110fb0d2f05");

test "HX6538 Ethos-U55-64 silicon parity: avgpool_2x2_s2" {
    try runCase(.{
        .stream = &avgpool_2x2_s2_stream,
        .ro = &.{},
        .ifm_base = 0x20,
        .ifm = &avgpool_2x2_s2_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &avgpool_2x2_s2_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=264, pmccntr=518, crc32=0x9bc9d8c1
const avgpool_3x3_s2_same_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000050, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0004010B, 0x0004010C, 0x0004010A,
    0x00070104, 0x00004005, 0x00000028, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0x00000109, 0x00010105, 0x00000107, 0x00010100, 0x00010101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00020112,
    0x00020111, 0x0002011B, 0x0002011C, 0x0002011A, 0x00070113, 0x00004015,
    0x00000018, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0x00000118,
    0x81010114, 0x00020121, 0x00020120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00004024, 0x00000001, 0x00020116, 0x00020115, 0x00070117,
    0x0004010D, 0x000C012D, 0x00000124, 0x0000012F, 0x00010005, 0xFFFF0000,
};
const avgpool_3x3_s2_same_ifm = hexBytes("17adf1d387c379c6c296f251bc9c418abcad53357b723b94579d219f15b4dfbc22117111e0043d0a1035de9ef7cca0fa" ++
    "45656d8ad857e4f01c3d5a33ed2ac85e06adc14ffded57d720f8256a0af0671c1d896ed7436b6d272937c851e144e4a8" ++
    "30b5175e1746e298f3166aa6eb5aed9004cf3047dca7b37a1dc392c53fd7498298696ac69295c4454698d332c69668a2" ++
    "8da30ad78023120703952d31b292bfb1d707b0c0eca770aca2361e6894877b8b5f82bf9563e1254ead5389a906a61d91" ++
    "15c0d9831db05dea");
const avgpool_3x3_s2_same_ofm = hexBytes("0cf70cd3c4e010ce0add2808020810d528d51e1affe537ee0d1615cff60afbeb03ff1f05d512ffe0f2cb1f1dd5ee08f3" ++
    "cb1af2edd4a63ebfd9f2f2e9ceba2ae4d4d3e6cdd5c313cd");

test "HX6538 Ethos-U55-64 silicon parity: avgpool_3x3_s2_same" {
    try runCase(.{
        .stream = &avgpool_3x3_s2_same_stream,
        .ro = &.{},
        .ifm_base = 0x50,
        .ifm = &avgpool_3x3_s2_same_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &avgpool_3x3_s2_same_ofm,
    });
}
