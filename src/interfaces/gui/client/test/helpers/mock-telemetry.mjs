import { encodeMetricsReport, encodeText } from "../../dist/index.js";

export function buildMockMetricsPayload() {
  return encodeMetricsReport({
    hostCpuPercent: 25,
    hostRssMb: 64,
    hostThreads: 4,
    cpu0LoadPercent: 88,
    cpu0Pinned: 1,
    cpu0RamUsedBytes: 0x2000,
    cpu0RamTotalBytes: 0x10000,
    cpu1LoadPercent: 5,
    cpu1Pinned: 0,
    cpu1RamUsedBytes: 0x1000,
    cpu1RamTotalBytes: 0x8000,
    dmaTransfers: 42n,
    dmaStallCycles: 12n,
    busContentionCycles: 5n,
    irqCount: 99n,
    irqMaxLatencyCycles: 64n,
    irqLatencyBuckets: [10n, 20n, 30n, 25n, 14n, 0n, 0n, 0n],
    npuActiveCycles: 7500n,
    npuStallCycles: 2500n,
    cpu0MspLowestSp: 0x2000_1c00,
    cpu0MspMaxUsedBytes: 1024,
    cpu0PspLowestSp: 0x2000_3e00,
    cpu0PspMaxUsedBytes: 512,
  });
}

export function buildMockCoveragePayload() {
  return encodeText(JSON.stringify({
    schema_version: 1,
    summary: {
      files: 1,
      functions_found: 1,
      functions_hit: 1,
      function_pct: 100,
      lines_found: 2,
      lines_hit: 2,
      line_pct: 100,
      branches_found: 2,
      branches_hit: 1,
      branch_pct: 50,
      mcdc_decisions_total: 1,
      mcdc_decisions_covered: 1,
      mcdc_conditions_total: 2,
      mcdc_conditions_covered: 2,
      mcdc_pct: 100,
      unmapped_blocks: 0,
      unmapped_branches: 0,
    },
    files: [{
      path: "src/app.c",
      functions_found: 1,
      functions_hit: 1,
      lines_found: 2,
      lines_hit: 2,
      branches_found: 2,
      branches_hit: 1,
      functions: [{ name: "app_step", start_line: 12, start_pc: 0x02000200, hits: 4 }],
      lines: [{ line: 12, hits: 4 }, { line: 13, hits: 4 }],
      branches: [{ line: 13, pc: 0x0200020c, block_id: 1, taken: 4, not_taken: 0 }],
    }],
  }));
}
