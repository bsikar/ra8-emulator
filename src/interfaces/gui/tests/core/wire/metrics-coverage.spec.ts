import {
  Core,
  LEGACY_METRICS_REPORT_BYTES,
  METRICS_REPORT_BYTES,
  Method,
  decodeCoverageSnapshotPayload,
  decodeMetricsReport,
  encodeCoverageRequest,
  encodeMetricsReport,
  encodeText,
  parseCoverageSnapshot,
} from 'ra8-rpc-client';

function buildManual184ByteMetrics(): Uint8Array {
  const buf = new Uint8Array(184);
  const v = new DataView(buf.buffer);
  v.setUint32(0, 37, true);
  v.setUint32(4, 215, true);
  v.setUint32(8, 12, true);
  v.setUint8(12, 81);
  v.setUint8(13, 1);
  v.setUint32(14, 0x18000, true);
  v.setUint32(18, 0x80000, true);
  v.setUint8(22, 29);
  v.setUint8(23, 0);
  v.setUint32(24, 0x04000, true);
  v.setUint32(28, 0x40000, true);
  v.setBigUint64(32, 9001n, true);
  v.setBigUint64(40, 321n, true);
  v.setBigUint64(48, 77n, true);
  v.setBigUint64(56, 1024n, true);
  v.setBigUint64(64, 590n, true);
  for (let i = 0; i < 8; i++) {
    v.setBigUint64(72 + i * 8, BigInt((i + 1) * 10), true);
  }
  v.setBigUint64(136, 450_000n, true);
  v.setBigUint64(144, 50_000n, true);
  v.setUint32(152, 0x2000_1200, true);
  v.setUint32(156, 3584, true);
  v.setUint32(160, 0x2000_2c00, true);
  v.setUint32(164, 1024, true);
  v.setUint32(168, 0x2001_0a00, true);
  v.setUint32(172, 1536, true);
  v.setUint32(176, 0x2001_1f00, true);
  v.setUint32(180, 256, true);
  return buf;
}

describe('184-byte MetricsReport and CoverageSnapshot wire codecs', () => {
  it('decodes exact little-endian 184-byte MetricsReport byte offsets and round-trips cleanly', () => {
    expect(METRICS_REPORT_BYTES).toBe(184);
    expect(LEGACY_METRICS_REPORT_BYTES).toBe(32);

    const raw = buildManual184ByteMetrics();
    const decoded = decodeMetricsReport(raw);
    expect(decoded.hostCpuPercent).toBe(37);
    expect(decoded.hostRssMb).toBe(215);
    expect(decoded.hostThreads).toBe(12);
    expect(decoded.cpu0LoadPercent).toBe(81);
    expect(decoded.cpu0Pinned).toBe(1);
    expect(decoded.cpu0RamUsedBytes).toBe(0x18000);
    expect(decoded.cpu0RamTotalBytes).toBe(0x80000);
    expect(decoded.cpu1LoadPercent).toBe(29);
    expect(decoded.cpu1Pinned).toBe(0);
    expect(decoded.cpu1RamUsedBytes).toBe(0x04000);
    expect(decoded.cpu1RamTotalBytes).toBe(0x40000);
    expect(decoded.dmaTransfers).toBe(9001n);
    expect(decoded.dmaStallCycles).toBe(321n);
    expect(decoded.busContentionCycles).toBe(77n);
    expect(decoded.irqCount).toBe(1024n);
    expect(decoded.irqMaxLatencyCycles).toBe(590n);
    expect(decoded.irqLatencyBuckets).toEqual([10n, 20n, 30n, 40n, 50n, 60n, 70n, 80n]);
    expect(decoded.npuActiveCycles).toBe(450_000n);
    expect(decoded.npuStallCycles).toBe(50_000n);
    expect(decoded.cpu0MspLowestSp).toBe(0x2000_1200);
    expect(decoded.cpu0MspMaxUsedBytes).toBe(3584);
    expect(decoded.cpu0PspLowestSp).toBe(0x2000_2c00);
    expect(decoded.cpu0PspMaxUsedBytes).toBe(1024);
    expect(decoded.cpu1MspLowestSp).toBe(0x2001_0a00);
    expect(decoded.cpu1MspMaxUsedBytes).toBe(1536);
    expect(decoded.cpu1PspLowestSp).toBe(0x2001_1f00);
    expect(decoded.cpu1PspMaxUsedBytes).toBe(256);

    const reencoded = encodeMetricsReport(decoded);
    expect(reencoded.length).toBe(184);
    expect(decodeMetricsReport(reencoded)).toEqual(decoded);
  });

  it('supports 32-byte legacy MetricsReport payloads and rejects truncated buffers', () => {
    const legacy = buildManual184ByteMetrics().subarray(0, 32);
    const decoded = decodeMetricsReport(legacy);
    expect(decoded.hostCpuPercent).toBe(37);
    expect(decoded.cpu1RamTotalBytes).toBe(0x40000);
    expect(decoded.dmaTransfers).toBe(0n);
    expect(decoded.irqLatencyBuckets).toEqual([0n, 0n, 0n, 0n, 0n, 0n, 0n, 0n]);
    expect(decoded.cpu0MspLowestSp).toBe(0);

    expect(() => decodeMetricsReport(new Uint8Array(31))).toThrow(/Truncated MetricsReport/);
    expect(() => decodeMetricsReport(new Uint8Array(100))).toThrow(/Truncated MetricsReport: requires 184 bytes/);
  });

  it('encodes coverage opcodes and parses CoverageSnapshot JSON strictly', () => {
    expect(Method.CoverageSnapshot).toBe(0x01ab);
    expect(Method.CoverageReset).toBe(0x01ac);
    expect(Array.from(encodeCoverageRequest(Core.Cpu0))).toEqual([0]);
    expect(Array.from(encodeCoverageRequest(Core.Cpu1))).toEqual([1]);

    const json = JSON.stringify({
      schema_version: 1,
      summary: {
        files: 2,
        functions_found: 5,
        functions_hit: 4,
        function_pct: 80.0,
        lines_found: 20,
        lines_hit: 15,
        line_pct: 75.0,
        branches_found: 8,
        branches_hit: 6,
        branch_pct: 75.0,
        mcdc_decisions_total: 2,
        mcdc_decisions_covered: 1,
        mcdc_conditions_total: 4,
        mcdc_conditions_covered: 3,
        mcdc_pct: 75.0,
        unmapped_blocks: 3,
        unmapped_branches: 1,
      },
      files: [
        {
          path: 'src/foc_loop.c',
          functions_found: 2,
          functions_hit: 2,
          lines_found: 10,
          lines_hit: 9,
          branches_found: 4,
          branches_hit: 3,
          functions: [{ name: 'foc_step', start_line: 14, start_pc: 0x0200_1000, hits: 120 }],
          lines: [{ line: 14, hits: 120 }, { line: 18, hits: 0 }],
          branches: [{ line: 16, pc: 0x0200_1014, block_id: 7, taken: 100, not_taken: 20 }],
        },
      ],
    });

    const parsed = parseCoverageSnapshot(json);
    expect(parsed.schema_version).toBe(1);
    expect(parsed.summary.mcdc_pct).toBe(75);
    expect(parsed.summary.unmapped_blocks).toBe(3);
    expect(parsed.files[0]?.functions[0]?.name).toBe('foc_step');
    expect(parsed.files[0]?.branches[0]?.taken).toBe(100);

    const payload = decodeCoverageSnapshotPayload(encodeText(json));
    expect(payload.snapshot).toEqual(parsed);

    expect(() => parseCoverageSnapshot('{not-json')).toThrow(/Invalid CoverageSnapshot JSON/);
    expect(() => parseCoverageSnapshot('{"schema_version":2,"summary":{},"files":[]}')).toThrow(
      /Unsupported CoverageSnapshot schema_version/
    );
  });
});
