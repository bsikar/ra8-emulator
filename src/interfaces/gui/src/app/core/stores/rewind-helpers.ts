import { type DecodedDiff, ErrorCode } from 'ra8-rpc-client';
import type { RecentBundleEntry } from '../../features/bundles/bundle-summary';
import { formatHex32 } from '../../shared/utils/hex';

const RECENT_BUNDLES_KEY = 'ra8.recentBundles.v1';

export interface RewindBookmark {
  name: string;
  place: string;
  branch: number;
  r: bigint;
  virtualNs: bigint;
  count?: bigint;
}

export interface DiffStateRow {
  entity: string;
  beforeVal: string;
  afterVal: string;
  delta: string;
  scope: string;
}

export function formatSeekPoint(
  branch: number,
  r: bigint | number,
  phase = 'cpu0',
  offset = 0,
  gap = 'retired'
): string {
  return `${branch}:${r.toString()}:${phase}:${offset}:${gap}`;
}

export function isPendingForkError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  const code = String(ErrorCode.AppRefused);
  const hex = `0x${ErrorCode.AppRefused.toString(16)}`;
  return msg.includes(code) || msg.toLowerCase().includes(hex);
}

export function mapDiffRows(diff: DecodedDiff): DiffStateRow[] {
  const rows: DiffStateRow[] = [];
  for (const reg of diff.regs) {
    rows.push({
      entity: reg.name,
      beforeVal: formatHex32(reg.valA),
      afterVal: formatHex32(reg.valB),
      delta: `^0x${((reg.valA ^ reg.valB) >>> 0).toString(16)}`,
      scope: `CPU${reg.core}`,
    });
  }
  for (const page of diff.pages) {
    rows.push({
      entity: `Page ${formatHex32(page.address)}`,
      beforeVal: page.hasA ? `${page.objA.length}B` : 'absent',
      afterVal: page.hasB ? `${page.objB.length}B` : 'absent',
      delta: `space ${page.space} #${page.pageIndex}`,
      scope: 'Memory',
    });
  }
  for (const periph of diff.periphs) {
    rows.push({
      entity: `${periph.unit}+0x${periph.offset.toString(16)}`,
      beforeVal: formatHex32(periph.oldVal),
      afterVal: formatHex32(periph.newVal),
      delta: `mask 0x${(periph.changedBytes >>> 0).toString(16)}`,
      scope: 'Peripheral',
    });
  }
  return rows;
}

const SINGLE_WORDS = new Set(['prev', 'next', 'start', 'end']);
const AT_ROUND_RE = /^@r?(\d+)$/i;
const TIME_RE = /^\d+(ns|us|ms|s)$/i;
const POINT_TUPLE_RE = /^\d+:\d+:(cpu0|cpu1|board):\d+:(retired|polled|irq)$/i;
const SPACE_KW_RE = /^(frame|iter|bm)\s+\S+$/i;
const DIR_KW_RE = /^(isr|rtos)\s+(prev|next)$/i;
const MARKER_RE = /^marker\s+\S+\s+\d+$/i;

/** Normalizes user seek input to match `src/session/history/seek_target.zig`. */
export function normalizeSeekTarget(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const atRound = AT_ROUND_RE.exec(trimmed);
  if (atRound?.[1]) return `@r${atRound[1]}`;
  const clean = trimmed.replace(/^@/, '');
  if (!clean) return null;
  if (SINGLE_WORDS.has(clean.toLowerCase())) return clean.toLowerCase();
  if (TIME_RE.test(clean) || POINT_TUPLE_RE.test(clean)) return clean.toLowerCase();
  if (SPACE_KW_RE.test(clean) || DIR_KW_RE.test(clean) || MARKER_RE.test(clean)) return clean;
  const colonMatch = /^(frame|iter|bm):(\S+)$/i.exec(clean);
  if (colonMatch?.[1] && colonMatch[2]) return `${colonMatch[1].toLowerCase()} ${colonMatch[2]}`;
  if (/^\d+$/.test(clean)) return `iter ${clean}`;
  return null;
}

export function loadRecentBundles(onError: (err: unknown, ctx: string) => void): RecentBundleEntry[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const raw = localStorage.getItem(RECENT_BUNDLES_KEY);
    if (!raw) return [];
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? (parsed as RecentBundleEntry[]) : [];
  } catch (err) {
    onError(err, 'Recent bundles storage');
    return [];
  }
}

export function saveRecentBundles(list: readonly RecentBundleEntry[], onError: (msg: string) => void): void {
  if (typeof localStorage === 'undefined') return;
  try {
    localStorage.setItem(RECENT_BUNDLES_KEY, JSON.stringify(list));
  } catch (err) {
    onError(`Bundle storage write failed: ${err instanceof Error ? err.message : String(err)}`);
  }
}
