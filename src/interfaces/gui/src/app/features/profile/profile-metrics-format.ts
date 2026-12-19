import {
  IRQ_LATENCY_BUCKET_LABELS,
  type IrqLatencyBuckets,
  type StackReport,
} from 'ra8-rpc-client';
import { formatHex32 } from '../../shared/utils/hex';
import { NEVER_LOW_SP, computePspWatermark } from '../../shared/utils/stack-math';

export interface PspDisplayState {
  summary: string;
  percentUsed: number;
  nearLimit: boolean;
}

export interface IrqHistogramBar {
  label: string;
  count: bigint;
  heightPct: number;
  sharePct: number;
}

export interface NpuUtilizationStats {
  activeCycles: bigint;
  stallCycles: bigint;
  totalCycles: bigint;
  activePct: number;
  stallPct: number;
}

export function toSparklinePoints(values: readonly number[], maxFloor = 100): string {
  if (values.length === 0) return '';
  const peak = Math.max(1, maxFloor, ...values);
  return values
    .map((val, idx) => {
      const x = values.length === 1 ? 0 : Math.round((idx * 160) / (values.length - 1));
      const y = Math.round(26 - (Math.max(0, val) / peak) * 22);
      return `${x},${y}`;
    })
    .join(' ');
}

export function computePspDisplay(rep: StackReport | null, psplim?: number): PspDisplayState {
  const limit = psplim !== undefined ? psplim : (rep?.base ?? 0);
  const wm = computePspWatermark(rep, limit);
  if (!rep || !rep.hasStack || rep.size <= 0 || !wm.touched) {
    return { summary: wm.summary, percentUsed: 0, nearLimit: wm.nearLimit };
  }
  const effective = wm.lowPsp !== NEVER_LOW_SP ? wm.lowPsp : wm.psp;
  const top = (rep.base >>> 0) + (rep.size >>> 0);
  const rawUsed = top >= effective ? top - effective : 0;
  const used = Math.max(0, Math.min(rep.size >>> 0, rawUsed));
  const percentUsed = Math.min(100, Math.round((used / (rep.size >>> 0)) * 100));
  return {
    summary: wm.summary,
    percentUsed,
    nearLimit: wm.nearLimit || percentUsed >= 85,
  };
}

export function formatCompactCount(value: bigint): string {
  const n = Number(value);
  if (!Number.isFinite(n)) return value.toString();
  if (n >= 1_000_000_000) return `${(n / 1_000_000_000).toFixed(2)}G`;
  if (n >= 1_000_000) return `${(n / 1_000_000).toFixed(2)}M`;
  if (n >= 10_000) return `${(n / 1_000).toFixed(1)}K`;
  return n.toLocaleString('en-US');
}

const SHORT_IRQ_LABELS = ['<8', '<16', '<32', '<64', '<128', '<256', '<512', '≥512'] as const;

export function buildIrqHistogram(buckets: IrqLatencyBuckets): IrqHistogramBar[] {
  let maxVal = 0n;
  let total = 0n;
  for (const v of buckets) {
    if (v > maxVal) maxVal = v;
    total += v;
  }
  return IRQ_LATENCY_BUCKET_LABELS.map((rawLabel, idx) => {
    const count = buckets[idx] ?? 0n;
    const heightPct = maxVal > 0n ? Math.max(count > 0n ? 8 : 0, Math.round(Number((count * 100n) / maxVal))) : 0;
    const sharePct = total > 0n ? Math.round(Number((count * 1000n) / total)) / 10 : 0;
    const label = SHORT_IRQ_LABELS[idx] ?? rawLabel;
    return { label, count, heightPct, sharePct };
  });
}

export function computeNpuUtilization(activeCycles: bigint, stallCycles: bigint): NpuUtilizationStats {
  const totalCycles = activeCycles + stallCycles;
  if (totalCycles <= 0n) {
    return { activeCycles, stallCycles, totalCycles: 0n, activePct: 0, stallPct: 0 };
  }
  const activePct = Math.round(Number((activeCycles * 1000n) / totalCycles)) / 10;
  const stallPct = Math.round(Number((stallCycles * 1000n) / totalCycles)) / 10;
  return { activeCycles, stallCycles, totalCycles, activePct, stallPct };
}

export function formatHwStackHwm(lowestSp: number, maxUsedBytes: number): string {
  if (lowestSp === 0 && maxUsedBytes === 0) return 'Untouched';
  const usedLabel = maxUsedBytes >= 1024
    ? `${(maxUsedBytes / 1024).toFixed(1)} KiB`
    : `${maxUsedBytes} B`;
  return lowestSp > 0 ? `${formatHex32(lowestSp)} · ${usedLabel}` : usedLabel;
}
