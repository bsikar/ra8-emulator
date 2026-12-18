//! RA8P1/RA8D2 BGA289 without MIPI: 208 GPIO pads, port/pin order.
//! Sources: RA8P1 DS R01DS0439EJ0130 Tables 1.15/1.17; RA8D2 HUM
//! R01UH1065EJ0130 Tables 20.2 and 20.7..20.20 (pp 838..840, 856..870).
//! IRQ and analog columns cross-checked against the RA8P1 pin list.
//! HUM's P606 "IR24" is IRQ24 in the datasheet. P200 is NMI, not IRQ.
//! Each functions bit is the corresponding five-bit PSEL value; bit 0 is
//! GPIO/default. There are no output-only or analog-only GPIO pads.
//! This is the non-MIPI superset, not a package/feature-set selector:
//! MIPI products reserve additional pads; SiP internally connects others.

const std = @import("std");

pub const Record = struct {
    irq: ?u5,
    analog: bool,
    output: bool,
    functions: u32,
};

pub const records = [_]Record{
    .{ .irq = 6, .analog = true, .output = true, .functions = 0x00000001 }, // P000
    .{ .irq = 7, .analog = true, .output = true, .functions = 0x00000001 }, // P001
    .{ .irq = 8, .analog = true, .output = true, .functions = 0x00000001 }, // P002
    .{ .irq = 29, .analog = true, .output = true, .functions = 0x00000001 }, // P003
    .{ .irq = 9, .analog = true, .output = true, .functions = 0x00000001 }, // P004
    .{ .irq = 10, .analog = true, .output = true, .functions = 0x00000001 }, // P005
    .{ .irq = 11, .analog = true, .output = true, .functions = 0x00000001 }, // P006
    .{ .irq = 28, .analog = true, .output = true, .functions = 0x00000001 }, // P007
    .{ .irq = 12, .analog = true, .output = true, .functions = 0x00000001 }, // P008
    .{ .irq = 13, .analog = true, .output = true, .functions = 0x00000001 }, // P009
    .{ .irq = 14, .analog = true, .output = true, .functions = 0x00000001 }, // P010
    .{ .irq = 16, .analog = true, .output = true, .functions = 0x00000001 }, // P011
    .{ .irq = 15, .analog = true, .output = true, .functions = 0x00000001 }, // P012
    .{ .irq = 14, .analog = true, .output = true, .functions = 0x00000001 }, // P013
    .{ .irq = 27, .analog = true, .output = true, .functions = 0x00000001 }, // P014
    .{ .irq = 13, .analog = true, .output = true, .functions = 0x00000001 }, // P015
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x1040406F }, // P100
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x1040006F }, // P101
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x1001046F }, // P102
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x1041446D }, // P103
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x1040046D }, // P104
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x50402459 }, // P105
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x5040045F }, // P106
    .{ .irq = 31, .analog = false, .output = true, .functions = 0x1040041F }, // P107
    .{ .irq = 24, .analog = false, .output = true, .functions = 0x00200009 }, // P108
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x00200009 }, // P109
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x00200009 }, // P110
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x00200009 }, // P111
    .{ .irq = 27, .analog = false, .output = true, .functions = 0x42240C5D }, // P112
    .{ .irq = 28, .analog = false, .output = true, .functions = 0x42240C5D }, // P113
    .{ .irq = 30, .analog = false, .output = true, .functions = 0x02242C5D }, // P114
    .{ .irq = 31, .analog = false, .output = true, .functions = 0x02240C5D }, // P115
    .{ .irq = null, .analog = false, .output = false, .functions = 0x00000001 }, // P200
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x00000001 }, // P201
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x40292059 }, // P202
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x40290059 }, // P203
    .{ .irq = 26, .analog = false, .output = true, .functions = 0x002824DF }, // P204
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x002802DF }, // P205
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x41EC8A0D }, // P206
    .{ .irq = 25, .analog = false, .output = true, .functions = 0x02400009 }, // P207
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x0001022D }, // P208
    .{ .irq = 25, .analog = false, .output = true, .functions = 0x0001022D }, // P209
    .{ .irq = 24, .analog = false, .output = true, .functions = 0x0000402D }, // P210
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x0000402D }, // P211
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x0000002F }, // P212
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x4000042D }, // P213
    .{ .irq = 21, .analog = false, .output = false, .functions = 0x00000001 }, // P214
    .{ .irq = 20, .analog = false, .output = false, .functions = 0x00000001 }, // P215
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x42202859 }, // P300
    .{ .irq = 6, .analog = false, .output = true, .functions = 0x4220081F }, // P301
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x4220081D }, // P302
    .{ .irq = 29, .analog = false, .output = true, .functions = 0x02002019 }, // P303
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x4160800D }, // P304
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x4160800D }, // P305
    .{ .irq = 28, .analog = false, .output = true, .functions = 0x41E0800D }, // P306
    .{ .irq = 27, .analog = false, .output = true, .functions = 0x41E0A01D }, // P307
    .{ .irq = 26, .analog = false, .output = true, .functions = 0x4060822D }, // P308
    .{ .irq = 25, .analog = false, .output = true, .functions = 0x03408229 }, // P309
    .{ .irq = 24, .analog = false, .output = true, .functions = 0x03C0802B }, // P310
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x0241C02F }, // P311
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x0AC1C02F }, // P312
    .{ .irq = 27, .analog = false, .output = true, .functions = 0x00280061 }, // P313
    .{ .irq = 28, .analog = false, .output = true, .functions = 0x00200461 }, // P314
    .{ .irq = 29, .analog = false, .output = true, .functions = 0x00004061 }, // P315
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x002484AB }, // P400
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x002180AD }, // P401
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x00654421 }, // P402
    .{ .irq = 14, .analog = false, .output = true, .functions = 0x00644429 }, // P403
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x00640429 }, // P404
    .{ .irq = 30, .analog = false, .output = true, .functions = 0x01E4A01B }, // P405
    .{ .irq = 31, .analog = false, .output = true, .functions = 0x01648059 }, // P406
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x00584EAB }, // P407
    .{ .irq = 7, .analog = false, .output = true, .functions = 0x40580CAD }, // P408
    .{ .irq = 6, .analog = false, .output = true, .functions = 0x40580CA5 }, // P409
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x00584CAF }, // P410
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x00584C2F }, // P411
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x0058082F }, // P412
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x4040080D }, // P413
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x00418859 }, // P414
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x00418859 }, // P415
    .{ .irq = 24, .analog = true, .output = true, .functions = 0x08280419 }, // P500
    .{ .irq = 25, .analog = true, .output = true, .functions = 0x08280019 }, // P501
    .{ .irq = 26, .analog = true, .output = true, .functions = 0x08282019 }, // P502
    .{ .irq = 6, .analog = false, .output = true, .functions = 0x0020880D }, // P503
    .{ .irq = 7, .analog = false, .output = true, .functions = 0x0020880D }, // P504
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x0020880D }, // P505
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x0020880D }, // P506
    .{ .irq = 10, .analog = false, .output = true, .functions = 0x0240C82D }, // P507
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x0040882D }, // P508
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x4040C829 }, // P509
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x40408829 }, // P510
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x00412099 }, // P511
    .{ .irq = 14, .analog = false, .output = true, .functions = 0x00410099 }, // P512
    .{ .irq = 31, .analog = true, .output = true, .functions = 0x0240A019 }, // P513
    .{ .irq = 13, .analog = false, .output = true, .functions = 0x02402099 }, // P514
    .{ .irq = 12, .analog = false, .output = true, .functions = 0x02402099 }, // P515
    .{ .irq = 30, .analog = false, .output = true, .functions = 0x50400409 }, // P600
    .{ .irq = 29, .analog = false, .output = true, .functions = 0x50002219 }, // P601
    .{ .irq = 28, .analog = false, .output = true, .functions = 0x50000019 }, // P602
    .{ .irq = 27, .analog = false, .output = true, .functions = 0x50000019 }, // P603
    .{ .irq = 26, .analog = false, .output = true, .functions = 0x10002019 }, // P604
    .{ .irq = 25, .analog = false, .output = true, .functions = 0x10000019 }, // P605
    .{ .irq = 24, .analog = false, .output = true, .functions = 0x10000801 }, // P606
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x10000801 }, // P607
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x00008C2D }, // P608
    .{ .irq = 29, .analog = false, .output = true, .functions = 0x42010C5D }, // P609
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x4201085D }, // P610
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x02102E5D }, // P611
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x02102859 }, // P612
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x0210081F }, // P613
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x0210082F }, // P614
    .{ .irq = 7, .analog = false, .output = true, .functions = 0x0210082D }, // P615
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x01648059 }, // P700
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x41E4A059 }, // P701
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x41E48059 }, // P702
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x09E0824B }, // P703
    .{ .irq = 26, .analog = false, .output = true, .functions = 0x08E1804F }, // P704
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x09C1806F }, // P705
    .{ .irq = 7, .analog = false, .output = true, .functions = 0x0950822B }, // P706
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x0A508229 }, // P707
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x0044ACD9 }, // P708
    .{ .irq = 10, .analog = false, .output = true, .functions = 0x0040A8D9 }, // P709
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x02408859 }, // P710
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x0240406B }, // P711
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x0240006B }, // P712
    .{ .irq = 14, .analog = false, .output = true, .functions = 0x0240001B }, // P713
    .{ .irq = 13, .analog = false, .output = true, .functions = 0x02400019 }, // P714
    .{ .irq = 12, .analog = false, .output = true, .functions = 0x02400019 }, // P715
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x1000001F }, // P800
    .{ .irq = 12, .analog = false, .output = true, .functions = 0x1040001F }, // P801
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x1000001D }, // P802
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x1000201D }, // P803
    .{ .irq = 14, .analog = false, .output = true, .functions = 0x1000201D }, // P804
    .{ .irq = 30, .analog = true, .output = true, .functions = 0x02408011 }, // P805
    .{ .irq = 0, .analog = true, .output = true, .functions = 0x02408011 }, // P806
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x02000009 }, // P807
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x10000029 }, // P808
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x10000021 }, // P809
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x48204029 }, // P810
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x48280029 }, // P811
    .{ .irq = 23, .analog = true, .output = true, .functions = 0x08284029 }, // P812
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x0800C82D }, // P813
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x00090009 }, // P814
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x00090009 }, // P815
    .{ .irq = 30, .analog = false, .output = true, .functions = 0x00000025 }, // P900
    .{ .irq = 31, .analog = false, .output = true, .functions = 0x00004027 }, // P901
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x02048A09 }, // P902
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x02000009 }, // P903
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x02400009 }, // P904
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x0BC08429 }, // P905
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x4BCC8419 }, // P906
    .{ .irq = 10, .analog = false, .output = true, .functions = 0x4BCCA419 }, // P907
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x4B598419 }, // P908
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x4B598419 }, // P909
    .{ .irq = 7, .analog = false, .output = true, .functions = 0x02400009 }, // P910
    .{ .irq = 6, .analog = false, .output = true, .functions = 0x02400009 }, // P911
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x02400009 }, // P912
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x02400209 }, // P913
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x02002019 }, // P914
    .{ .irq = 8, .analog = false, .output = true, .functions = 0x02000019 }, // P915
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x0220CC2D }, // PA00
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x02208C2D }, // PA01
    .{ .irq = 31, .analog = false, .output = true, .functions = 0x00208C1D }, // PA02
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x00208C1D }, // PA03
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x0020AC1D }, // PA04
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x0820A81D }, // PA05
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x0820881D }, // PA06
    .{ .irq = 16, .analog = false, .output = true, .functions = 0x08208A2D }, // PA07
    .{ .irq = 6, .analog = false, .output = true, .functions = 0x0200082D }, // PA08
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x02000829 }, // PA09
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x0A00C829 }, // PA10
    .{ .irq = 10, .analog = false, .output = true, .functions = 0x0000482D }, // PA11
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x0000082D }, // PA12
    .{ .irq = 12, .analog = false, .output = true, .functions = 0x0000482D }, // PA13
    .{ .irq = 13, .analog = false, .output = true, .functions = 0x0000082D }, // PA14
    .{ .irq = 14, .analog = false, .output = true, .functions = 0x08008829 }, // PA15
    .{ .irq = 10, .analog = false, .output = true, .functions = 0x0BD04429 }, // PB00
    .{ .irq = 12, .analog = false, .output = true, .functions = 0x0240CC29 }, // PB01
    .{ .irq = 11, .analog = false, .output = true, .functions = 0x03C08429 }, // PB02
    .{ .irq = 13, .analog = false, .output = true, .functions = 0x03408429 }, // PB03
    .{ .irq = 9, .analog = false, .output = true, .functions = 0x0340C429 }, // PB04
    .{ .irq = 15, .analog = false, .output = true, .functions = 0x02400029 }, // PB05
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x02404029 }, // PB06
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x02400009 }, // PB07
    .{ .irq = 28, .analog = false, .output = true, .functions = 0x10004829 }, // PC00
    .{ .irq = 27, .analog = false, .output = true, .functions = 0x10000829 }, // PC01
    .{ .irq = 26, .analog = false, .output = true, .functions = 0x10004829 }, // PC02
    .{ .irq = 25, .analog = false, .output = true, .functions = 0x10000829 }, // PC03
    .{ .irq = 24, .analog = false, .output = true, .functions = 0x10000829 }, // PC04
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x10000809 }, // PC05
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x10000809 }, // PC06
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x10000809 }, // PC07
    .{ .irq = 29, .analog = false, .output = true, .functions = 0x10000809 }, // PC08
    .{ .irq = 5, .analog = false, .output = true, .functions = 0x10000801 }, // PC09
    .{ .irq = 4, .analog = false, .output = true, .functions = 0x10000809 }, // PC10
    .{ .irq = 3, .analog = false, .output = true, .functions = 0x00402819 }, // PC11
    .{ .irq = 2, .analog = false, .output = true, .functions = 0x00402819 }, // PC12
    .{ .irq = 1, .analog = false, .output = true, .functions = 0x00400819 }, // PC13
    .{ .irq = 0, .analog = false, .output = true, .functions = 0x0040081D }, // PC14
    .{ .irq = 30, .analog = false, .output = true, .functions = 0x00010815 }, // PC15
    .{ .irq = 23, .analog = false, .output = true, .functions = 0x0001482D }, // PD00
    .{ .irq = 22, .analog = false, .output = true, .functions = 0x00602019 }, // PD01
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x00600019 }, // PD02
    .{ .irq = 21, .analog = false, .output = true, .functions = 0x00700019 }, // PD03
    .{ .irq = 20, .analog = false, .output = true, .functions = 0x00702019 }, // PD04
    .{ .irq = 19, .analog = false, .output = true, .functions = 0x00700019 }, // PD05
    .{ .irq = 18, .analog = false, .output = true, .functions = 0x00700009 }, // PD06
    .{ .irq = 17, .analog = false, .output = true, .functions = 0x00700009 }, // PD07
};

const pads = @This();

test "canonical pad records preserve port order and hardware exceptions" {
    try std.testing.expectEqual(@as(usize, 208), pads.records.len);
    try std.testing.expectEqual(@as(?u5, 6), pads.records[0].irq); // P000
    try std.testing.expectEqual(@as(u32, 1), pads.records[0].functions);
    try std.testing.expect(!pads.records[32].output); // P200
    try std.testing.expectEqual(@as(?u5, 10), pads.records[176].irq); // PB00
    try std.testing.expectEqual(@as(?u5, 28), pads.records[184].irq); // PC00
    try std.testing.expectEqual(@as(?u5, 23), pads.records[200].irq); // PD00
    try std.testing.expectEqual(@as(?u5, 17), pads.records[207].irq); // PD07
    for (pads.records) |pad| {
        try std.testing.expect(pad.functions & 1 != 0);
        try std.testing.expect(pad.functions & 0x8000_0000 == 0);
    }
}
