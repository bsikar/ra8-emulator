import type { WorkspaceSearchResult } from 'ra8-rpc-client';
import { isHiddenToolPath } from '../../features/editor/workspace-tree-helpers';
import { formatHex32 } from '../../shared/utils/hex';
import type { RecentWorkspaceEntry } from '../stores/workspace.store';

export type SearchCategory = 'files' | 'symbols' | 'text' | 'actions';
export type SearchEverywhereTab = 'all' | SearchCategory;

export interface SearchCandidate {
  id: string;
  category: SearchCategory;
  title: string;
  subtitle?: string;
  path?: string;
  address?: number;
  line?: number;
  column?: number;
  shortcut?: string;
  baseScore?: number;
  preMatched?: boolean;
  fileGroupPath?: string;
  onSelect?: (item?: SearchResultItem) => void | Promise<void>;
}

export interface SearchResultItem extends SearchCandidate {
  score: number;
  matchIndices: number[];
}

export interface SearchTextGroupEntry {
  item: SearchResultItem;
  flatIndex: number;
}

export interface SearchTextFileGroupView {
  path: string;
  entries: SearchTextGroupEntry[];
}

export type SearchProviderFn = (query: string, tab: SearchEverywhereTab) => readonly SearchCandidate[];

export type SearchJumpTarget =
  | { kind: 'address'; address: number; normalized: string }
  | { kind: 'line'; line: number; fileFilter: string };

export interface SearchJumpHandlers {
  onAddress?: (address: number) => void | Promise<void>;
  onLine?: (line: number, filePath?: string) => void | Promise<void>;
  onWorkspace?: (ws: RecentWorkspaceEntry) => void | Promise<void>;
}

export interface WorkspaceSearchRunner {
  isAvailable: () => boolean;
  search: (args: {
    query: string;
    regex: boolean;
    caseInsensitive: boolean;
  }) => Promise<WorkspaceSearchResult | null>;
  openMatch: (path: string, line: number) => void | Promise<void>;
}

const RECENT_SEARCH_KEY = 'ra8.search.recent.v1';

/** Reads persisted Search Everywhere recent queries from `localStorage`. */
export function loadRecentSearchQueries(onError: (msg: string) => void): string[] {
  if (typeof localStorage === 'undefined') return [];
  try {
    const raw = localStorage.getItem(RECENT_SEARCH_KEY);
    if (!raw) return [];
    const parsed: unknown = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((item): item is string => typeof item === 'string') : [];
  } catch (err) {
    onError(`Recent search load failed: ${err instanceof Error ? err.message : String(err)}`);
    return [];
  }
}

/** Persists Search Everywhere recent queries to `localStorage`. */
export function saveRecentSearchQueries(queries: readonly string[], onError: (msg: string) => void): void {
  if (typeof localStorage === 'undefined') return;
  try {
    localStorage.setItem(RECENT_SEARCH_KEY, JSON.stringify(queries));
  } catch (err) {
    onError(`Recent search save failed: ${err instanceof Error ? err.message : String(err)}`);
  }
}

/** Builds synthetic address/line jump candidates from parsed Search Everywhere input. */
export function buildJumpCandidates(
  jump: SearchJumpTarget | null,
  handlers: SearchJumpHandlers
): SearchCandidate[] {
  if (jump?.kind === 'address') {
    return [
      {
        id: `jump:addr:${jump.normalized}`,
        category: 'actions',
        title: `Jump to address ${jump.normalized}`,
        subtitle: 'Memory / Disassembly address jump',
        address: jump.address,
        baseScore: 1000,
        onSelect: handlers.onAddress ? () => handlers.onAddress!(jump.address) : undefined,
      },
    ];
  }
  if (jump?.kind === 'line' && !jump.fileFilter) {
    return [
      {
        id: `jump:line:${jump.line}`,
        category: 'actions',
        title: `Go to line ${jump.line}`,
        subtitle: 'Active source line jump',
        line: jump.line,
        baseScore: 1000,
        onSelect: handlers.onLine ? () => handlers.onLine!(jump.line) : undefined,
      },
    ];
  }
  return [];
}

/** Scores `query` as a fuzzy subsequence against `candidate`, returning highlight spans. */
export function scoreFuzzyMatch(
  query: string,
  candidate: string
): { score: number; matchIndices: number[] } | null {
  const q = query.trim().toLowerCase();
  if (!q) return { score: 0, matchIndices: [] };
  const text = candidate.toLowerCase();
  const indices: number[] = [];
  let qi = 0;
  let score = 0;
  let prevMatch = -2;

  for (let i = 0; i < text.length && qi < q.length; i++) {
    if (text[i] !== q[qi]) continue;
    indices.push(i);
    score += 10;
    if (i === prevMatch + 1) score += 15;
    if (i === 0 || '/_.- '.includes(candidate[i - 1] ?? '')) score += 12;
    if (candidate[i] !== text[i] && i > 0 && candidate[i - 1] === text[i - 1]) score += 8;
    prevMatch = i;
    qi += 1;
  }

  if (qi !== q.length) return null;
  if (text.startsWith(q)) score += 30;
  if (text === q) score += 50;
  score -= Math.max(0, candidate.length - q.length) * 0.25;
  return { score, matchIndices: indices };
}

/** Parses `0x<addr>`, `:<line>`, or `<file>:<line>` quick-jump expressions. */
export function parseSearchJumpTarget(rawQuery: string): SearchJumpTarget | null {
  const clean = rawQuery.trim();
  if (!clean) return null;

  if (/^0x[0-9a-fA-F_]+$/i.test(clean)) {
    const parsed = Number.parseInt(clean.slice(2).replace(/_/g, ''), 16);
    if (Number.isFinite(parsed)) {
      const address = parsed >>> 0;
      return { kind: 'address', address, normalized: formatHex32(address) };
    }
  }

  const lineOnly = /^:(\d+)$/.exec(clean);
  if (lineOnly?.[1]) {
    const line = Math.max(1, Number.parseInt(lineOnly[1], 10));
    return { kind: 'line', line, fileFilter: '' };
  }

  const fileLine = /^([^:\s]+):(\d+)$/.exec(clean);
  if (fileLine?.[1] && fileLine[2]) {
    const line = Math.max(1, Number.parseInt(fileLine[2], 10));
    return { kind: 'line', line, fileFilter: fileLine[1].trim() };
  }

  return null;
}

/** Computes highlight character indices within a workspace search preview line. */
export function computePreviewMatchIndices(
  preview: string,
  query: string,
  opts: { regex: boolean; caseSensitive: boolean }
): number[] {
  const needle = query.trim();
  if (!needle || !preview) return [];
  let start = -1;
  let length = 0;

  if (opts.regex) {
    try {
      const rx = new RegExp(needle, opts.caseSensitive ? '' : 'i');
      const m = rx.exec(preview);
      if (m && m[0].length > 0) {
        start = m.index;
        length = m[0].length;
      }
    } catch (err) {
      void err;
      return [];
    }
  } else {
    const hay = opts.caseSensitive ? preview : preview.toLowerCase();
    const q = opts.caseSensitive ? needle : needle.toLowerCase();
    start = hay.indexOf(q);
    length = q.length;
  }

  if (start < 0 || length <= 0) return [];
  const end = Math.min(preview.length, start + length);
  const out: number[] = [];
  for (let i = start; i < end; i++) out.push(i);
  return out;
}

/** Converts a backend `WorkspaceSearchResult` into pre-matched `SearchResultItem` entries. */
export function buildWorkspaceTextSearchItems(
  result: WorkspaceSearchResult | null,
  query: string,
  opts: { regex: boolean; caseSensitive: boolean },
  onOpenMatch: (path: string, line: number) => void | Promise<void>
): SearchResultItem[] {
  if (!result || result.results.length === 0) return [];
  const items: SearchResultItem[] = [];
  for (const group of result.results) {
    if (isHiddenToolPath(group.path)) continue;
    for (const match of group.matches) {
      const preview = match.preview.trim();
      items.push({
        id: `ws-text:${group.path}:${match.line}:${match.column}`,
        category: 'text',
        title: preview || match.preview,
        subtitle: `${group.path}:${match.line}`,
        path: group.path,
        fileGroupPath: group.path,
        line: match.line,
        column: match.column,
        preMatched: true,
        score: 1,
        matchIndices: computePreviewMatchIndices(preview || match.preview, query, opts),
        onSelect: () => onOpenMatch(group.path, match.line),
      });
    }
  }
  return items;
}
