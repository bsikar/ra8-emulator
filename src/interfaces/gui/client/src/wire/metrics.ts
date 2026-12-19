/**
 * Host/guest metrics, stack watermarks, folded profiler, and RTOS trace codecs
 * matching `src/interfaces/rpc/session/{metrics_wire,rpc,trace_wire}.zig`.
 */

import { decodeUtf8, readSlice } from "../transport/envelope.js";
import { Core, EventKind, LEGACY_METRICS_REPORT_BYTES, METRICS_REPORT_BYTES } from "./types.js";

export const IRQ_LATENCY_BUCKET_LABELS = [
  "<8",
  "8-15",
  "16-31",
  "32-63",
  "64-127",
  "128-255",
  "256-511",
  ">=512",
] as const;

export type IrqLatencyBuckets = readonly [
  bigint,
  bigint,
  bigint,
  bigint,
  bigint,
  bigint,
  bigint,
  bigint,
];

export interface MetricsReportBase {
  hostCpuPercent: number;
  hostRssMb: number;
  hostThreads: number;
  cpu0LoadPercent: number;
  cpu0Pinned: number;
  cpu0RamUsedBytes: number;
  cpu0RamTotalBytes: number;
  cpu1LoadPercent: number;
  cpu1Pinned: number;
  cpu1RamUsedBytes: number;
  cpu1RamTotalBytes: number;
}

export interface MetricsReportExtended {
  dmaTransfers: bigint;
  dmaStallCycles: bigint;
  busContentionCycles: bigint;
  irqCount: bigint;
  irqMaxLatencyCycles: bigint;
  irqLatencyBuckets: IrqLatencyBuckets;
  npuActiveCycles: bigint;
  npuStallCycles: bigint;
  cpu0MspLowestSp: number;
  cpu0MspMaxUsedBytes: number;
  cpu0PspLowestSp: number;
  cpu0PspMaxUsedBytes: number;
  cpu1MspLowestSp: number;
  cpu1MspMaxUsedBytes: number;
  cpu1PspLowestSp: number;
  cpu1PspMaxUsedBytes: number;
}

export interface MetricsReport extends MetricsReportBase, MetricsReportExtended {}

export type MetricsReportInput = MetricsReportBase & Partial<MetricsReportExtended>;

export interface StackReport {
  core: Core;
  msp: number;
  psp: number;
  lowMsp: number;
  lowPsp: number;
  hasStack: boolean;
  base: number;
  size: number;
  overflow: number;
}

export interface TraceEvent {
  core: Core;
  kind: EventKind;
  virtualNs: bigint;
  thread: number;
  exception: number;
  name: string;
}

const ZERO_BUCKETS: IrqLatencyBuckets = [0n, 0n, 0n, 0n, 0n, 0n, 0n, 0n];

function toU64(value: bigint | number | undefined): bigint {
  if (typeof value === "bigint") return BigInt.asUintN(64, value);
  if (typeof value === "number" && Number.isFinite(value)) {
    return BigInt.asUintN(64, BigInt(Math.trunc(value)));
  }
  return 0n;
}

export function decodeMetricsReport(data: Uint8Array): MetricsReport {
  if (data.length < LEGACY_METRICS_REPORT_BYTES) {
    throw new Error(
      `Truncated MetricsReport: requires ${METRICS_REPORT_BYTES} bytes (or ${LEGACY_METRICS_REPORT_BYTES}-byte legacy payload)`
    );
  }
  if (data.length > LEGACY_METRICS_REPORT_BYTES && data.length < METRICS_REPORT_BYTES) {
    throw new Error(`Truncated MetricsReport: requires ${METRICS_REPORT_BYTES} bytes`);
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const base: MetricsReportBase = {
    hostCpuPercent: view.getUint32(0, true),
    hostRssMb: view.getUint32(4, true),
    hostThreads: view.getUint32(8, true),
    cpu0LoadPercent: view.getUint8(12),
    cpu0Pinned: view.getUint8(13),
    cpu0RamUsedBytes: view.getUint32(14, true),
    cpu0RamTotalBytes: view.getUint32(18, true),
    cpu1LoadPercent: view.getUint8(22),
    cpu1Pinned: view.getUint8(23),
    cpu1RamUsedBytes: view.getUint32(24, true),
    cpu1RamTotalBytes: view.getUint32(28, true),
  };

  if (data.length === LEGACY_METRICS_REPORT_BYTES) {
    return {
      ...base,
      dmaTransfers: 0n,
      dmaStallCycles: 0n,
      busContentionCycles: 0n,
      irqCount: 0n,
      irqMaxLatencyCycles: 0n,
      irqLatencyBuckets: [...ZERO_BUCKETS] as unknown as IrqLatencyBuckets,
      npuActiveCycles: 0n,
      npuStallCycles: 0n,
      cpu0MspLowestSp: 0,
      cpu0MspMaxUsedBytes: 0,
      cpu0PspLowestSp: 0,
      cpu0PspMaxUsedBytes: 0,
      cpu1MspLowestSp: 0,
      cpu1MspMaxUsedBytes: 0,
      cpu1PspLowestSp: 0,
      cpu1PspMaxUsedBytes: 0,
    };
  }

  const buckets: IrqLatencyBuckets = [
    view.getBigUint64(72, true),
    view.getBigUint64(80, true),
    view.getBigUint64(88, true),
    view.getBigUint64(96, true),
    view.getBigUint64(104, true),
    view.getBigUint64(112, true),
    view.getBigUint64(120, true),
    view.getBigUint64(128, true),
  ];

  return {
    ...base,
    dmaTransfers: view.getBigUint64(32, true),
    dmaStallCycles: view.getBigUint64(40, true),
    busContentionCycles: view.getBigUint64(48, true),
    irqCount: view.getBigUint64(56, true),
    irqMaxLatencyCycles: view.getBigUint64(64, true),
    irqLatencyBuckets: buckets,
    npuActiveCycles: view.getBigUint64(136, true),
    npuStallCycles: view.getBigUint64(144, true),
    cpu0MspLowestSp: view.getUint32(152, true),
    cpu0MspMaxUsedBytes: view.getUint32(156, true),
    cpu0PspLowestSp: view.getUint32(160, true),
    cpu0PspMaxUsedBytes: view.getUint32(164, true),
    cpu1MspLowestSp: view.getUint32(168, true),
    cpu1MspMaxUsedBytes: view.getUint32(172, true),
    cpu1PspLowestSp: view.getUint32(176, true),
    cpu1PspMaxUsedBytes: view.getUint32(180, true),
  };
}

export function encodeMetricsReport(report: MetricsReportInput): Uint8Array {
  const buf = new Uint8Array(METRICS_REPORT_BYTES);
  const view = new DataView(buf.buffer);
  view.setUint32(0, report.hostCpuPercent, true);
  view.setUint32(4, report.hostRssMb, true);
  view.setUint32(8, report.hostThreads, true);
  view.setUint8(12, report.cpu0LoadPercent);
  view.setUint8(13, report.cpu0Pinned);
  view.setUint32(14, report.cpu0RamUsedBytes, true);
  view.setUint32(18, report.cpu0RamTotalBytes, true);
  view.setUint8(22, report.cpu1LoadPercent);
  view.setUint8(23, report.cpu1Pinned);
  view.setUint32(24, report.cpu1RamUsedBytes, true);
  view.setUint32(28, report.cpu1RamTotalBytes, true);

  view.setBigUint64(32, toU64(report.dmaTransfers), true);
  view.setBigUint64(40, toU64(report.dmaStallCycles), true);
  view.setBigUint64(48, toU64(report.busContentionCycles), true);
  view.setBigUint64(56, toU64(report.irqCount), true);
  view.setBigUint64(64, toU64(report.irqMaxLatencyCycles), true);
  const buckets = report.irqLatencyBuckets ?? ZERO_BUCKETS;
  for (let i = 0; i < 8; i++) {
    view.setBigUint64(72 + i * 8, toU64(buckets[i]), true);
  }
  view.setBigUint64(136, toU64(report.npuActiveCycles), true);
  view.setBigUint64(144, toU64(report.npuStallCycles), true);
  view.setUint32(152, report.cpu0MspLowestSp ?? 0, true);
  view.setUint32(156, report.cpu0MspMaxUsedBytes ?? 0, true);
  view.setUint32(160, report.cpu0PspLowestSp ?? 0, true);
  view.setUint32(164, report.cpu0PspMaxUsedBytes ?? 0, true);
  view.setUint32(168, report.cpu1MspLowestSp ?? 0, true);
  view.setUint32(172, report.cpu1MspMaxUsedBytes ?? 0, true);
  view.setUint32(176, report.cpu1PspLowestSp ?? 0, true);
  view.setUint32(180, report.cpu1PspMaxUsedBytes ?? 0, true);
  return buf;
}

export function decodeStackReport(data: Uint8Array): StackReport {
  if (data.length < 30) throw new Error("Truncated StackReport: requires 30 bytes");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    core: view.getUint8(0) as Core,
    msp: view.getUint32(1, true),
    psp: view.getUint32(5, true),
    lowMsp: view.getUint32(9, true),
    lowPsp: view.getUint32(13, true),
    hasStack: view.getUint8(17) !== 0,
    base: view.getUint32(18, true),
    size: view.getUint32(22, true),
    overflow: view.getUint32(26, true),
  };
}

export function encodeFoldedAsk(
  core: Core,
  thread = 0xffffffff,
  fromNs = 0n,
  toNs = 0xffffffffffffffffn
): Uint8Array {
  const buf = new Uint8Array(21);
  const view = new DataView(buf.buffer);
  view.setUint8(0, core);
  view.setUint32(1, thread >>> 0, true);
  view.setBigUint64(5, fromNs, true);
  view.setBigUint64(13, toNs, true);
  return buf;
}

export function decodeTraceEvent(data: Uint8Array): TraceEvent {
  if (data.length < 20) throw new Error("Truncated TraceEvent");
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  return {
    core: view.getUint8(0) as Core,
    kind: view.getUint8(1) as EventKind,
    virtualNs: view.getBigUint64(2, true),
    thread: view.getUint32(10, true),
    exception: view.getUint16(14, true),
    name: decodeUtf8(readSlice(data, { val: 16 })),
  };
}
