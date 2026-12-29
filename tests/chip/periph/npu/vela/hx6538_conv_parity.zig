//! Ethos-U55-64 silicon parity tests for convolution, depthwise convolution,
//! and fully connected Vela command streams captured on real Himax HX6538
//! silicon (ID=0x10104201, CONFIG=0x00001006: 64 MACs/cc, 16 KiB SHRAM).
//!
//! Architectural note: HX6538 integrates Ethos-U55-64 (64 MACs/cycle,
//! Cortex-M55) whereas RA8P1 integrates Ethos-U55-256 (256 MACs/cycle,
//! Cortex-M85). Both share identical int8 micro-block depth (8) and functional
//! Vela ISA math, so identical command streams produce bit-exact output
//! tensors on both; CONFIG.macs_per_cc (6 vs 8), SHRAM size, and hardware
//! cycle counts differ and are never fabricated across targets.
const std = @import("std");
const ra8 = @import("ra8");
const npu = ra8.chip.periph.npu;
const vela = npu.vela;
const store_memory = @import("../../store_memory.zig");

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

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=296, pmccntr=994, crc32=0xd289a4f5
const conv_3x3_s1_relu_stream = [_]u32{
    0x0001010F, 0x00004000, 0x000000D0, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0004010B, 0x0004010C, 0x0004010A,
    0x00070104, 0x00004005, 0x00000028, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0xFFF90109, 0x00010105, 0x00000107, 0x00010100, 0x00010101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00040112,
    0x00040111, 0x0004011B, 0x0004011C, 0x0004011A, 0x00070113, 0x00004015,
    0x00000028, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0x00050118,
    0x00010114, 0x00020121, 0x00020120, 0x00040122, 0x00000128, 0x00004020,
    0x00000050, 0x00004021, 0x00000280, 0x00000129, 0x00004022, 0x00000000,
    0x00004023, 0x00000050, 0x00000125, 0x00050126, 0x007F0127, 0x00040116,
    0x00040115, 0x00070117, 0x0004010D, 0x000C012D, 0x00000124, 0x0000012F,
    0x00000002, 0xFFFF0000,
};
const conv_3x3_s1_relu_ro = hexBytes("1c0000000039063a6d26e1feffffff2a482d45259800000000708dbd5325fdfeffffffb6d24d6225f6feffffff8a17de" ++
    "70255bffffffffd15c6e7f2577000000000b51ff462468feffffffae73474e24e0115401dcee04906adeac9ee1ff9be2" ++
    "d80c014c6ae361aacfbb040029b02f2822877a610090828f5d9f1dce2af952acb9a07f7dae00a04e5f3327b2cd56851f" ++
    "13c407bd01008d795c023537f201a0e2e368481939bc1e006af1a7ef35b9d7989fa8383bf9c7b601202b70336f4e5275" ++
    "3200ec3e2487d2359ea3c8f3ad0fb25401805c7414e285d49f0b00a80121fda779f49dab893f619408c8660028018754" ++
    "5fec6a3b00ac0ae6e16cc367afcbddbbca84c5bf0240e40b579ff0326b00c836d643ba974eeb098b9c3e774b070047be" ++
    "cd3be0ffa40380374cea843157dd9e5052d436ac542f001ce7ecd5d4824cdd0700a446ad0b30eb744dbf2316999cf8cb" ++
    "00a06a4d0a7055aef5016090deb58d2cff4f54cf897b16a540ed01c0a52185d400657a01c0ba3c973774457b37b67ed2" ++
    "51f401e0c22c5396d47b9696888f7684427a0060e687570713703500a4a8333b23dcfb9503406b453404b82bb37dac44" ++
    "64a56cf075005039cdcd44cfb79d0060fcd07d32d6ceb7455fc29c41db5d0400bbb2ab418ec7384300902b217dcabaee" ++
    "6e84043bd6fab73f0144340d3c20dbba1b0096ba748e1e915a8b655eec41cc320780d5209ea4597bb17900c812740fc4" ++
    "de5d7f97d8ae700ea9de1d0032cdb3f3aad1fc9982b3be9e0a9b0380d6b51a1f3376ad00c03ec4915762a9bf93ddc2fd" ++
    "c3bc5700607e223bc22e3701805af4de74f6b7c66658841c5b325d00c0fca0d9a237c96700481da13204cc94fd8faa1a" ++
    "0845f3ac720780230292189bd04b06801eaa8ed25353753faa1834ea46be00207d2ad6ad065871e1c6d085300098d311" ++
    "705c4c70df780300289eec67072ce2ff1f379618faffffffffffffffffffffffffffffffffffffffffffff01e0ffffff");
const conv_3x3_s1_relu_ifm = hexBytes("f2b35f39e864fd1fd92bb778e306bf42bc826e91b022752606e084ddf8ec5e04b29169d4622215db618e2f8a3e4f10fd" ++
    "ce36410b37f1d0b1fb5d767af2a23e4c767775833edde21e3a812d677fd951a5cadbb7a0bc7ce014889911291c126448" ++
    "9636c772b778a16210f36f87bdef23452230584d586838be821a35160d3a24cef2990de96d05440a53d5cd0fb6dd53bd" ++
    "5f1e045af85f6f6eccb133f60763a88c6246b39724eb720834a034d77912ac7b7882dc5b4525965141940b680fe5236f" ++
    "2bb8ad69c640789c");
const conv_3x3_s1_relu_ofm = hexBytes("3f0537060505075e0505057f056e7f057f7f0528057f0c057f0524050505057f7f59330505057f050505057f7f7f7f7f" ++
    "051905056f29050505050531055a7f7f054a05407f0505057f4e7f057f057f05054d057f0572057f0545210505050505" ++
    "217f0505363905050532050505050505057f0505050507737f05187d05055709054f3b7f7f05050d14050505057f7f7f" ++
    "05052f0505057f7f057f0505057f7f05050505057f05187f4c05050505050505050505057f052f057f05057f7f057f05" ++
    "05052305057f7f7f");

test "HX6538 Ethos-U55-64 silicon parity: conv_3x3_s1_relu" {
    try runCase(.{
        .stream = &conv_3x3_s1_relu_stream,
        .ro = &conv_3x3_s1_relu_ro,
        .ifm_base = 0xD0,
        .ifm = &conv_3x3_s1_relu_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &conv_3x3_s1_relu_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=296, pmccntr=672, crc32=0x8c3e5379
const conv_3x3_s2_asym_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000040, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0005010B, 0x0005010C, 0x0005010A,
    0x00070104, 0x00004005, 0x00000030, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0xFFFB0109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00020112,
    0x00020111, 0x0002011B, 0x0002011C, 0x0002011A, 0x00050113, 0x00004015,
    0x00000012, 0x00004014, 0x00000006, 0x00004016, 0x00000001, 0x00070118,
    0x00010114, 0x00020121, 0x00020120, 0x00070122, 0x00000128, 0x00004020,
    0x00000040, 0x00004021, 0x000001E0, 0x00000129, 0x00004022, 0x00000000,
    0x00004023, 0x00000040, 0x00000125, 0xFF800126, 0x007F0127, 0x00020116,
    0x00020115, 0x00070117, 0x0004010D, 0x000C012D, 0x00000124, 0x0000012F,
    0x00000002, 0xFFFF0000,
};
const conv_3x3_s2_asym_ro = hexBytes("9efeffffff8066666625bf0000000038000040245cfeffffffe0cccc4c24df01000000d899995924c300000000806666" ++
    "662477feffffffc83333732400000000600d5c010a000676e0f293cf310110a93bbf61b7ab07001bef3bb4f1c2e6ce3b" ++
    "7cc5724eb600908d7a19e3d9c4f8ff2da4a3244c13ac0f70578b4c9ea2f904005fe3e0c06bc8590110baf068654d0a0b" ++
    "0033600be29a734533c7bc31f6ae94f09fc04455b87782f00ff4150c475fb4730000007288b8cd689a6882e9c8ebca88" ++
    "52008083e7dc8bc1180ef03b4187b5da26deff3f5a963f09695c0700e3466df17b98450040511aeec96ced00008e24f0" ++
    "820a3fb01da8b0e286a7830080937a259f1bcbf3ffc97077de8bd9cc1f6066d76af199540300d8f7b5414d342500303b" ++
    "8aa98ffb0a0500f57135f456efd296b5421543086af04f5b26b35dd003fc0fad9aae003444ea000000d22faa368bb3bc" ++
    "0bf83b134cf52c0070e3b22ab58e590cf01751e6bed2328cff4f547c551a8bc30400428bd088898d03001032c25662cd" ++
    "3c03003020bc22b325b4c3b2a4915e690a0040d98063a31198f8ffd4eb6db29c8b240fa02c34d0658d42060040a70603" ++
    "da7242005081bed7ef4095020035ba11d3086d06f3f83b30384acdf07fbb743eb11fe0f40f61ccd73065853e000000c1" ++
    "d7499123d5a7d9d53d9a36a8e700c016f7a429ed6c05f063472cd63dc5eeffefabb301a1ffffffffffffffffffffffff" ++
    "ffffffffffffffffffffff7f00f8ffff");
const conv_3x3_s2_asym_ifm = hexBytes("7b92ccca4328feeace93863995b473012729fabe1642fd6c594bd15e663291e0be33c57228cc5cd0c8a4cb30ba8fa737" ++
    "06b93c2cb9e70192d159c1a15d360a6a843295434fe286479520038a778f8ae7746e47fed91921ca5bddc92885067a66" ++
    "1c7059dcbad543d5f3d10c4b94cf3a536ff5c0c44d9540a72ab9eb3462362f87a9a2b70576ec3f6c54e906805b99e2bf" ++
    "a8debec82e7e21626358c748cbc93a5819d7c540db19058370cca61245a5062939f742251aa2cb93ea3d9ba43d0bdf5e" ++
    "473c7d215d2ceb457368b631e7241ae82733432e43f7ed7183e9d8c943a474e612bef281f732490920928a4a3a9dbcf6" ++
    "a5f4d0ca98f92803de8223262e827a9ba0d71fa13d61be371edd54bab37b11ed0e6b3d2a98eade39bba92daf65841c0a");
const conv_3x3_s2_asym_ofm = hexBytes("80c680807f807f80807f8080807f7f807f80eb7f80808080607f7f807f7f807f7f8031807f80777f8053f7807f80805c" ++
    "627f697b8080");

test "HX6538 Ethos-U55-64 silicon parity: conv_3x3_s2_asym" {
    try runCase(.{
        .stream = &conv_3x3_s2_asym_stream,
        .ro = &conv_3x3_s2_asym_ro,
        .ifm_base = 0x40,
        .ifm = &conv_3x3_s2_asym_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &conv_3x3_s2_asym_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=296, pmccntr=606, crc32=0x1279a6fe
const dwconv_3x3_s2_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000050, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0005010B, 0x0005010C, 0x0005010A,
    0x00070104, 0x00004005, 0x00000030, 0x00004004, 0x00000008, 0x00004006,
    0x00000001, 0xFFFB0109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00020112,
    0x00020111, 0x0002011B, 0x0002011C, 0x0002011A, 0x00070113, 0x00004015,
    0x00000018, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0x00070118,
    0x00010114, 0x00020121, 0x00020120, 0x00030122, 0x00000128, 0x00004020,
    0x00000050, 0x00004021, 0x00000080, 0x00000129, 0x00004022, 0x00000000,
    0x00004023, 0x00000050, 0x00000125, 0xFF800126, 0x007F0127, 0x00020116,
    0x00020115, 0x00070117, 0x0004010D, 0x000C012D, 0x00000124, 0x0000012F,
    0x00000003, 0xFFFF0000,
};
const dwconv_3x3_s2_ro = hexBytes("3a00000000ca615369256e00000000a847e17a258afeffffffc396374624e000000000b389fe4e246effffffff477cc5" ++
    "57244c00000000366f8c602478feffffffca61536924fdffffffff14551a7224380250f12dd6d866368654e362a19078" ++
    "482818d8a79767f7c6b606f6e5d5b5a58555452595bf00b0763e56e79ab01f07002c17343899677ecc13c4e0fdce0e00" ++
    "ff69e658eae5ee23e7ae0f00b27931212cd12904540b00fca908e084deed3c360034599d142a00d89dc817ff3ffd3f00" ++
    "fcffffffffffffffffffffffffffffff");
const dwconv_3x3_s2_ifm = hexBytes("1a7e8cbce949650ea360c667d5f515d715019602786ac02df494aaff4330dc43618424949fe28181ade01c595ab443d2" ++
    "8ea62025c07535a036884ef102587122861df58e18b22e048b313009ab1ac83f89564813dfce351ee3bbd1c32a1032ee" ++
    "dc77ab7334e73a599917d49fd1052e5d72f5d2531f320789bdb1176bdbccd3eb3321bcf84e4e85837646a17f106344af" ++
    "bb5543b5af9f82573aa3ee54f03d5e93718c953562f59a74a571326074807e98bf3c2df97ed479911ba5d5d5c675b166" ++
    "3f2d89b7b681843ecf131de504da9c31c07d31e4e8c678646c640a08937f53447a76d3a08a63e7c89e4d5396b7eab6d9" ++
    "3c4f807631b4fb8c37fe88b83e78306a0b81100fc4bd4aef627635f15383e21d82edc7aa0568f62ead83e69f6a932ceb");
const dwconv_3x3_s2_ofm = hexBytes("d280e6ec03807f80807f4b8077807f7ea07f3e7fe97fcf7ff680b47f80937f808045ad78007f7f7f4af0d57f7b807f7a" ++
    "fc8081e4775fb0800e802280d87fc580d280d7802080017f");

test "HX6538 Ethos-U55-64 silicon parity: dwconv_3x3_s2" {
    try runCase(.{
        .stream = &dwconv_3x3_s2_stream,
        .ro = &dwconv_3x3_s2_ro,
        .ifm_base = 0x50,
        .ifm = &dwconv_3x3_s2_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &dwconv_3x3_s2_ofm,
    });
}

// HX6538 Ethos-U55-64 silicon golden: status=0xffff0022, qread=296, pmccntr=364, crc32=0xedf1e227
const fc_16x8_relu_stream = [_]u32{
    0x0001010F, 0x00004000, 0x00000010, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0000010B, 0x0000010C, 0x0000010A,
    0x000F0104, 0x00004005, 0x00000010, 0x00004004, 0x00000010, 0x00004006,
    0x00000001, 0xFFF50109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x00000000, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x00000112,
    0x00000111, 0x0000011B, 0x0000011C, 0x0000011A, 0x00070113, 0x00004015,
    0x00000008, 0x00004014, 0x00000008, 0x00004016, 0x00000001, 0xFFFD0118,
    0x00010114, 0x00000121, 0x00000120, 0x00000122, 0x00000128, 0x00004020,
    0x00000050, 0x00004021, 0x000000C0, 0x00000129, 0x00004022, 0x00000000,
    0x00004023, 0x00000050, 0x00000125, 0xFFFD0126, 0x007F0127, 0x00000116,
    0x00000115, 0x00070117, 0x0004010D, 0x000C012D, 0x00000124, 0x0000012F,
    0x00000002, 0xFFFF0000,
};
const fc_16x8_relu_ro = hexBytes("07000000009c66666625e4ffffffff9c666666258cffffffff9c6666662591ffffffff9c6666662519010000009c6666" ++
    "662574ffffffff9c66666625fcffffffff9c666666252dffffffff9c66666625f00354f14d5567d0d9872717f7c606c6" ++
    "755434f4e33303c372623202b2614111f18050e039f300b07593bbc1d2b4f68d2e006c1938f07ef6dab67be7d34ce1dd" ++
    "0030ab9f4005c4c73da41fea6ce10800766eb57006f90b0063d9623e06694604b4903a880200d0a16c7da9baa81576df" ++
    "1b206063303dcf938d03404d1200a048f541f63183beed1aa201801708e412bb3f0d00e4693ca0362be3ce3efe9bf592" ++
    "780300deaf739977f2ffce9b82ffffffffffffffffffffffffffff01feffffff");
const fc_16x8_relu_ifm = hexBytes("bdf31989f92daeb5810edf481677d524");
const fc_16x8_relu_ofm = hexBytes("fd7f7f7ffdfd05fd");

test "HX6538 Ethos-U55-64 silicon parity: fc_16x8_relu" {
    try runCase(.{
        .stream = &fc_16x8_relu_stream,
        .ro = &fc_16x8_relu_ro,
        .ifm_base = 0x10,
        .ifm = &fc_16x8_relu_ifm,
        .ifm2_base = 0x0,
        .ifm2 = &.{},
        .ofm_base = 0x0,
        .golden = &fc_16x8_relu_ofm,
    });
}

test "HX6538 Ethos-U55-64 silicon parity via NPU MMIO QBASE/QSIZE/BASEP/CMD" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var unit = npu.Npu.init();
    unit.memory = core;

    const base: u32 = ra8.chip.core.memmap.dtcm_end - 0x4000;
    const cmd_at = base;
    const ro_at = base + 0x0400;
    const scratch_at = base + 0x1000;

    for (conv_3x3_s1_relu_stream, 0..) |w, i| {
        try core.writeWord(cmd_at + @as(u32, @intCast(i)) * 4, w);
    }
    try core.write(ro_at, &conv_3x3_s1_relu_ro);
    try core.write(scratch_at + 0xD0, &conv_3x3_s1_relu_ifm);

    unit.write(npu.win_base + npu.off.reset, 4, 0x1);
    try std.testing.expectEqual(@as(u32, 0x1), unit.read(npu.win_base + npu.off.prot, 4));
    try std.testing.expectEqual(npu.config_u55_256, unit.read(npu.win_base + npu.off.config, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(npu.win_base + npu.off.qread, 4));
    unit.write(npu.win_base + npu.off.config, 4, 0xDEAD_BEEF);
    unit.write(npu.win_base + npu.off.prot, 4, 0x3);
    unit.write(npu.win_base + npu.off.qread, 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 3), unit.faked);
    try std.testing.expectEqual(npu.config_u55_256, unit.read(npu.win_base + npu.off.config, 4));

    unit.write(npu.win_base + npu.off.qbase, 4, cmd_at);
    unit.write(npu.win_base + npu.off.qsize, 4, conv_3x3_s1_relu_stream.len * 4);
    unit.write(npu.regionAddress(0), 4, ro_at);
    unit.write(npu.regionAddress(1), 4, scratch_at);
    unit.write(npu.win_base + npu.off.command, 4, npu.field.cmd_run);

    const status = unit.read(npu.win_base + npu.off.status, 4);
    try std.testing.expectEqual(@as(u32, 0xFFFF_0022), status);
    try std.testing.expectEqual(@as(u32, conv_3x3_s1_relu_stream.len * 4), unit.read(npu.win_base + npu.off.qread, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.vela.jobs);

    unit.write(npu.win_base + npu.off.command, 4, 0xFFFF_0000 | npu.field.cmd_clear_irq);
    try std.testing.expectEqual(npu.field.status_cmd_end, unit.read(npu.win_base + npu.off.status, 4));

    var got: [conv_3x3_s1_relu_ofm.len]u8 = undefined;
    try core.read(scratch_at, &got);
    try std.testing.expectEqualSlices(u8, &conv_3x3_s1_relu_ofm, &got);
}

// HX6538 Ethos-U55-64 silicon golden for ROUND_MODE_TRUNCATE (1) on conv_3x3_s2_asym:
// status=0xffff0022, qread=296, pmccntr=678, crc32=0xa2ffd795.
const conv_3x3_s2_trunc_ofm = hexBytes(
    "80c680807f807f80807f8080807f7f807f80ec7f80808080607f7f807f7f807f7f8030807f80767f8053f7807f80805c" ++
        "627f687a8080",
);

test "HX6538 Ethos-U55-64 silicon parity: conv_3x3_s2 ROUND_MODE_TRUNCATE and ROUND_MODE_NATURAL" {
    var trunc_stream = conv_3x3_s2_asym_stream;
    var nat_stream = conv_3x3_s2_asym_stream;
    for (&trunc_stream, &nat_stream) |*tw, *nw| {
        if (tw.* & 0xC3FF == 0x0114) {
            tw.* = (tw.* & 0x3FFF_FFFF) | (1 << 30);
            nw.* = (nw.* & 0x3FFF_FFFF) | (2 << 30);
        }
    }
    try runCase(.{
        .stream = &trunc_stream,
        .ro = &conv_3x3_s2_asym_ro,
        .ifm_base = 0x40,
        .ifm = &conv_3x3_s2_asym_ifm,
        .ifm2_base = 0,
        .ifm2 = &.{},
        .ofm_base = 0,
        .golden = &conv_3x3_s2_trunc_ofm,
    });
    try runCase(.{
        .stream = &nat_stream,
        .ro = &conv_3x3_s2_asym_ro,
        .ifm_base = 0x40,
        .ifm = &conv_3x3_s2_asym_ifm,
        .ifm2_base = 0,
        .ifm2 = &.{},
        .ofm_base = 0,
        .golden = &conv_3x3_s2_asym_ofm,
    });
}

test "HX6538 Ethos-U55-64 reports 4x MAC compute cycles vs RA8P1 Ethos-U55-256 over MMIO" {
    const core64 = try store_memory.open();
    defer store_memory.close(core64);
    const core256 = try store_memory.open();
    defer store_memory.close(core256);

    var u64_npu = npu.Npu.initAt(0x5302_0000, npu.config_u55_64);
    u64_npu.memory = core64;
    var u256_npu = npu.Npu.init();
    u256_npu.memory = core256;

    const base: u32 = ra8.chip.core.memmap.dtcm_end - 0x4000;
    const cmd_at = base;
    const ro_at = base + 0x0400;
    const scratch_at = base + 0x1000;

    // conv_3x3_s1_relu_stream: 5x5x8 OFM x 3x3x8 taps = 14,400 MACs (exact multiple of 256? 14400/64=225, 14400/256=57)
    // Use fc_16x8_relu_stream or conv_3x3_s1_relu_stream; let's check both U55-64 and U55-256 exact MAC cycle formula!
    for (conv_3x3_s1_relu_stream, 0..) |w, i| {
        try core64.writeWord(cmd_at + @as(u32, @intCast(i)) * 4, w);
        try core256.writeWord(cmd_at + @as(u32, @intCast(i)) * 4, w);
    }
    try core64.write(ro_at, &conv_3x3_s1_relu_ro);
    try core64.write(scratch_at + 0xD0, &conv_3x3_s1_relu_ifm);
    try core256.write(ro_at, &conv_3x3_s1_relu_ro);
    try core256.write(scratch_at + 0xD0, &conv_3x3_s1_relu_ifm);

    inline for (.{ .{ &u64_npu, @as(u32, 0x5302_0000) }, .{ &u256_npu, npu.win_base } }) |pair| {
        const unit = pair[0];
        const win = pair[1];
        unit.write(win + npu.off.qbase, 4, cmd_at);
        unit.write(win + npu.off.qsize, 4, conv_3x3_s1_relu_stream.len * 4);
        unit.write(win + npu.off.basep0, 4, ro_at);
        unit.write(win + npu.off.basep0 + npu.geometry.basep_stride, 4, scratch_at);
        unit.write(win + npu.off.command, 4, npu.field.cmd_run);
    }

    // 14,400 MACs: ceil(14400/64) = 225 cycles on U55-64 vs ceil(14400/256) = 57 cycles on U55-256.
    try std.testing.expectEqual(@as(u64, 14_400), u64_npu.vela.macs);
    try std.testing.expectEqual(@as(u64, 14_400), u256_npu.vela.macs);
    try std.testing.expectEqual(@as(u64, 225), u64_npu.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 57), u256_npu.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 4), npu.macsPerCycle(u256_npu.config) / npu.macsPerCycle(u64_npu.config));
}
