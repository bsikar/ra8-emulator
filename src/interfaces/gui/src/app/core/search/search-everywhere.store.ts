/**
 * Root Angular Signal store powering Search Everywhere with fuzzy match spans,
 * `0x...` address and `:line` jump parsing, pluggable providers, live workspace
 * regex search, and persisted recent queries.
 */

import { Injectable, computed, inject, signal } from '@angular/core';
import type { WorkspaceSearchResult } from 'ra8-rpc-client';
import { formatWorkspaceRpcError } from '../../features/editor/workspace-file-routing';
import { WorkspaceStore } from '../stores/workspace.store';
import { DoubleShiftDetector, type DoubleShiftKeyInput } from './double-shift';
import {
  type SearchCandidate,
  type SearchCategory,
  type SearchEverywhereTab,
  type SearchJumpHandlers,
  type SearchJumpTarget,
  type SearchProviderFn,
  type SearchResultItem,
  type SearchTextFileGroupView,
  type WorkspaceSearchRunner,
  buildJumpCandidates,
  buildWorkspaceTextSearchItems,
  loadRecentSearchQueries,
  parseSearchJumpTarget,
  saveRecentSearchQueries,
  scoreFuzzyMatch,
} from './search-everywhere-helpers';

export type {
  SearchCandidate,
  SearchCategory,
  SearchEverywhereTab,
  SearchJumpHandlers,
  SearchJumpTarget,
  SearchProviderFn,
  SearchResultItem,
  SearchTextFileGroupView,
  WorkspaceSearchRunner,
};
export { parseSearchJumpTarget, scoreFuzzyMatch };

const MAX_RECENT_QUERIES = 10;
const MAX_STANDARD_RESULTS = 40;
const WORKSPACE_SEARCH_DEBOUNCE_MS = 100;

@Injectable({ providedIn: 'root' })
export class SearchEverywhereStore {
  private readonly workspace = inject(WorkspaceStore);
  private readonly providers = signal<Array<{ id: string; fn: SearchProviderFn }>>([]);
  private readonly jumpHandlers = signal<SearchJumpHandlers>({});
  private readonly workspaceSearchRunner = signal<WorkspaceSearchRunner | null>(null);
  private readonly onOpenHooks = signal<Array<() => void>>([]);
  private readonly detector = new DoubleShiftDetector({ onTrigger: () => this.openSearch() });
  private readonly onStorageError = (msg: string): void => this.lastError.set(msg);

  private searchTimer: ReturnType<typeof setTimeout> | null = null;
  private searchGen = 0;

  public readonly open = signal<boolean>(false);
  public readonly query = signal<string>('');
  public readonly activeTab = signal<SearchEverywhereTab>('all');
  public readonly selectedIndex = signal<number>(0);
  public readonly lastError = signal<string | null>(null);
  public readonly recentQueries = signal<string[]>(loadRecentSearchQueries(this.onStorageError));

  public readonly regexEnabled = signal<boolean>(false);
  public readonly caseSensitive = signal<boolean>(false);
  public readonly workspaceTextLoading = signal<boolean>(false);
  public readonly workspaceTextError = signal<string | null>(null);
  public readonly workspaceTextResult = signal<WorkspaceSearchResult | null>(null);

  public readonly workspaceSearchAvailable = computed<boolean>(() => {
    const runner = this.workspaceSearchRunner();
    return Boolean(runner && runner.isAvailable());
  });

  public readonly standardResults = computed<SearchResultItem[]>(() => {
    const rawQuery = this.query();
    const tab = this.activeTab();
    const jump = parseSearchJumpTarget(rawQuery);
    const effectiveQuery = jump?.kind === 'line' ? jump.fileFilter : rawQuery.trim();
    const hasWorkspaceText = this.workspaceSearchAvailable() && rawQuery.trim().length > 0;
    const candidates = this.collectCandidates(rawQuery, tab, jump);
    const scored: SearchResultItem[] = [];

    for (const item of candidates) {
      if (tab !== 'all' && item.category !== tab) continue;
      if (hasWorkspaceText && item.category === 'text' && !item.fileGroupPath) continue;
      if (!effectiveQuery) {
        scored.push({ ...item, score: item.baseScore ?? 0, matchIndices: [] });
        continue;
      }
      const match = scoreFuzzyMatch(effectiveQuery, item.title);
      if (match) {
        scored.push({
          ...item,
          line: jump?.kind === 'line' && item.category === 'files' ? jump.line : item.line,
          score: match.score + (item.baseScore ?? 0),
          matchIndices: match.matchIndices,
        });
      } else if (item.subtitle && scoreFuzzyMatch(effectiveQuery, item.subtitle)) {
        scored.push({
          ...item,
          line: jump?.kind === 'line' && item.category === 'files' ? jump.line : item.line,
          score: 5 + (item.baseScore ?? 0),
          matchIndices: [],
        });
      }
    }

    scored.sort((a, b) => b.score - a.score || a.title.localeCompare(b.title));
    return scored.slice(0, MAX_STANDARD_RESULTS);
  });

  public readonly workspaceTextItems = computed<SearchResultItem[]>(() => {
    const tab = this.activeTab();
    if (tab !== 'all' && tab !== 'text') return [];
    const runner = this.workspaceSearchRunner();
    if (!runner) return [];
    return buildWorkspaceTextSearchItems(
      this.workspaceTextResult(),
      this.query(),
      { regex: this.regexEnabled(), caseSensitive: this.caseSensitive() },
      (path, line) => runner.openMatch(path, line)
    );
  });

  public readonly results = computed<SearchResultItem[]>(() => [
    ...this.standardResults(),
    ...this.workspaceTextItems(),
  ]);

  public readonly groupedTextResults = computed<SearchTextFileGroupView[]>(() => {
    const offset = this.standardResults().length;
    const items = this.workspaceTextItems();
    const byPath = new Map<string, SearchTextFileGroupView>();
    items.forEach((item, idx) => {
      const path = item.fileGroupPath ?? item.path ?? 'workspace';
      let group = byPath.get(path);
      if (!group) {
        group = { path, entries: [] };
        byPath.set(path, group);
      }
      group.entries.push({ item, flatIndex: offset + idx });
    });
    return Array.from(byPath.values());
  });

  public readonly selectedResult = computed<SearchResultItem | null>(() => {
    const list = this.results();
    if (list.length === 0) return null;
    return list[Math.max(0, Math.min(list.length - 1, this.selectedIndex()))] ?? null;
  });

  public openSearch(tab: SearchEverywhereTab = 'all', initialQuery = ''): void {
    this.activeTab.set(tab);
    this.query.set(initialQuery);
    this.selectedIndex.set(0);
    this.open.set(true);
    for (const hook of this.onOpenHooks()) hook();
    this.scheduleWorkspaceTextSearch(true);
  }

  public closeSearch(): void {
    this.clearPendingSearch();
    this.open.set(false);
    this.detector.reset();
  }

  public setQuery(next: string): void {
    this.query.set(next);
    this.selectedIndex.set(0);
    this.scheduleWorkspaceTextSearch(false);
  }

  public setTab(tab: SearchEverywhereTab): void {
    this.activeTab.set(tab);
    this.selectedIndex.set(0);
    this.scheduleWorkspaceTextSearch(true);
  }

  public toggleRegex(): void {
    this.regexEnabled.update((v) => !v);
    this.selectedIndex.set(0);
    this.scheduleWorkspaceTextSearch(true);
  }

  public toggleCaseSensitive(): void {
    this.caseSensitive.update((v) => !v);
    this.selectedIndex.set(0);
    this.scheduleWorkspaceTextSearch(true);
  }

  public moveSelection(delta: number): void {
    const len = this.results().length;
    if (len === 0) {
      this.selectedIndex.set(0);
      return;
    }
    this.selectedIndex.update((cur) => (((cur + delta) % len) + len) % len);
  }

  public registerProvider(id: string, fn: SearchProviderFn): () => void {
    this.providers.update((list) => [...list.filter((p) => p.id !== id), { id, fn }]);
    return () => this.providers.update((list) => list.filter((p) => p.id !== id));
  }

  public registerWorkspaceSearchRunner(runner: WorkspaceSearchRunner | null): () => void {
    this.workspaceSearchRunner.set(runner);
    return () => {
      if (this.workspaceSearchRunner() === runner) this.workspaceSearchRunner.set(null);
    };
  }

  public registerOnOpenHook(hook: () => void): () => void {
    this.onOpenHooks.update((list) => [...list, hook]);
    return () => this.onOpenHooks.update((list) => list.filter((h) => h !== hook));
  }

  public registerJumpHandlers(handlers: SearchJumpHandlers): void {
    this.jumpHandlers.update((prev) => ({ ...prev, ...handlers }));
  }

  public async runWorkspaceTextSearchNow(): Promise<WorkspaceSearchResult | null> {
    this.clearPendingSearch();
    return this.executeWorkspaceTextSearch();
  }

  public async executeResult(item: SearchResultItem | null = this.selectedResult()): Promise<boolean> {
    if (!item) return false;
    const trimmed = this.query().trim();
    if (trimmed) this.recordRecentQuery(trimmed);
    this.closeSearch();
    await item.onSelect?.(item);
    return true;
  }

  public handleWindowKeyDown(event: DoubleShiftKeyInput): void { this.detector.onKeyDown(event); }
  public handleWindowKeyUp(event: DoubleShiftKeyInput): boolean { return this.detector.onKeyUp(event); }
  public resetDoubleShift(): void { this.detector.reset(); }
  public clearRecentQueries(): void {
    this.recentQueries.set([]);
    saveRecentSearchQueries([], this.onStorageError);
  }

  private scheduleWorkspaceTextSearch(immediate: boolean): void {
    this.clearPendingSearch();
    const tab = this.activeTab();
    const trimmed = this.query().trim();
    const jump = parseSearchJumpTarget(trimmed);
    const skipForJump = jump?.kind === 'address' || (jump?.kind === 'line' && !jump.fileFilter);
    if (!this.open() || (tab !== 'all' && tab !== 'text') || !trimmed || skipForJump || !this.workspaceSearchAvailable()) {
      this.workspaceTextResult.set(null);
      this.workspaceTextError.set(null);
      this.workspaceTextLoading.set(false);
      return;
    }
    if (immediate) {
      void this.executeWorkspaceTextSearch();
      return;
    }
    this.searchTimer = setTimeout(() => {
      this.searchTimer = null;
      void this.executeWorkspaceTextSearch();
    }, WORKSPACE_SEARCH_DEBOUNCE_MS);
  }

  private clearPendingSearch(): void {
    if (this.searchTimer !== null) {
      clearTimeout(this.searchTimer);
      this.searchTimer = null;
    }
    this.searchGen += 1;
  }

  private async executeWorkspaceTextSearch(): Promise<WorkspaceSearchResult | null> {
    const runner = this.workspaceSearchRunner();
    const trimmed = this.query().trim();
    if (!runner || !runner.isAvailable() || !trimmed) return null;
    const gen = ++this.searchGen;
    this.workspaceTextLoading.set(true);
    this.workspaceTextError.set(null);
    try {
      const res = await runner.search({
        query: trimmed,
        regex: this.regexEnabled(),
        caseInsensitive: !this.caseSensitive(),
      });
      if (gen !== this.searchGen) return null;
      this.workspaceTextResult.set(res);
      return res;
    } catch (err) {
      if (gen !== this.searchGen) return null;
      this.workspaceTextError.set(formatWorkspaceRpcError(err, trimmed));
      this.workspaceTextResult.set(null);
      return null;
    } finally {
      if (gen === this.searchGen) this.workspaceTextLoading.set(false);
    }
  }

  private collectCandidates(rawQuery: string, tab: SearchEverywhereTab, jump: SearchJumpTarget | null): SearchCandidate[] {
    const out: SearchCandidate[] = buildJumpCandidates(jump, this.jumpHandlers());
    const onWorkspace = this.jumpHandlers().onWorkspace;
    for (const ws of this.workspace.recentWorkspaces()) {
      out.push({
        id: `workspace:${ws.id}`,
        category: 'files',
        title: ws.name,
        subtitle: ws.path || ws.wsUrl,
        path: ws.path,
        baseScore: ws.pinned ? 20 : 10,
        onSelect: onWorkspace ? () => onWorkspace(ws) : undefined,
      });
    }
    for (const provider of this.providers()) out.push(...provider.fn(rawQuery, tab));
    return out;
  }

  private recordRecentQuery(query: string): void {
    this.recentQueries.update((prev) => {
      const next = [query, ...prev.filter((q) => q !== query)].slice(0, MAX_RECENT_QUERIES);
      saveRecentSearchQueries(next, this.onStorageError);
      return next;
    });
  }
}
