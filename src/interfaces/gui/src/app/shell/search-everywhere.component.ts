import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  OnDestroy,
  OnInit,
  computed,
  effect,
  inject,
  viewChild,
} from '@angular/core';
import { Router } from '@angular/router';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import {
  type SearchEverywhereTab,
  SearchEverywhereStore,
  type SearchResultItem,
} from '../core/search/search-everywhere.store';
import { BoardStore } from '../core/stores/board.store';
import { DebugStore } from '../core/stores/debug.store';
import { RemoteHostsStore } from '../core/stores/remote-hosts.store';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { type TextHighlightSegment, splitHighlightSegments } from './search-highlight';
import { collectSymbolCandidates, collectTextCandidates } from './shell-ide-bridge';

interface TabOption {
  id: SearchEverywhereTab;
  label: string;
}

const SEARCH_TABS: readonly TabOption[] = [
  { id: 'all', label: 'All' },
  { id: 'files', label: 'Files' },
  { id: 'symbols', label: 'Symbols' },
  { id: 'text', label: 'Text' },
  { id: 'actions', label: 'Actions' },
];

@Component({
  selector: 'app-search-everywhere',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  templateUrl: './search-everywhere.component.html',
  styleUrl: './search-everywhere.component.css',
})
export class SearchEverywhereComponent implements OnInit, OnDestroy {
  protected readonly search = inject(SearchEverywhereStore);
  private readonly router = inject(Router);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly board = inject(BoardStore);
  private readonly debug = inject(DebugStore);
  private readonly remoteHosts = inject(RemoteHostsStore);
  protected readonly tabs = SEARCH_TABS;
  private readonly inputEl = viewChild<ElementRef<HTMLInputElement>>('searchInputEl');
  private cleanups: Array<() => void> = [];

  public ngOnInit(): void {
    const partialDeps = {
      router: this.router, rpc: this.rpc, board: this.board, debug: this.debug,
      workspace: null as never, cmdMode: null as never, searchEverywhere: this.search, vim: null as never,
    };
    this.cleanups.push(
      this.search.registerProvider('shell-symbols', () => collectSymbolCandidates(partialDeps)),
      this.search.registerProvider('shell-text', () => collectTextCandidates(partialDeps)),
      this.search.registerProvider('shell-hosts', () =>
        this.remoteHosts.profiles().map((host) => ({
          id: `host:${host.id}`,
          category: 'actions' as const,
          title: `Connect: ${host.name}`,
          subtitle: `${host.transportLabel} · ${host.endpointUrl}`,
          onSelect: async () => {
            const ok = await this.rpc.connect(host.wsUrl, false, { profileName: host.name });
            await this.router.navigateByUrl(ok ? '/debug' : '/connect');
          },
        }))
      )
    );
  }

  public ngOnDestroy(): void {
    for (const fn of this.cleanups) fn();
    this.cleanups = [];
  }

  protected readonly showTextOptions = computed<boolean>(() => {
    const tab = this.search.activeTab();
    return tab === 'all' || tab === 'text';
  });

  protected readonly showTextStatusBar = computed<boolean>(() => {
    if (!this.showTextOptions()) return false;
    return (
      this.search.workspaceTextLoading() ||
      this.search.workspaceTextError() !== null ||
      this.search.workspaceTextResult() !== null
    );
  });

  constructor() {
    effect(() => {
      if (this.search.open()) {
        queueMicrotask(() => this.inputEl()?.nativeElement.focus());
      }
    });
  }

  protected titleSegments(item: SearchResultItem): TextHighlightSegment[] {
    return splitHighlightSegments(item.title, item.matchIndices);
  }

  protected onQueryInput(event: Event): void {
    const target = event.target;
    if (target instanceof HTMLInputElement) {
      this.search.setQuery(target.value);
    }
  }

  protected runItem(item: SearchResultItem): void {
    void this.search.executeResult(item);
  }

  protected onDialogKeyDown(event: KeyboardEvent): void {
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      this.search.closeSearch();
      return;
    }
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      this.search.moveSelection(1);
      return;
    }
    if (event.key === 'ArrowUp') {
      event.preventDefault();
      this.search.moveSelection(-1);
      return;
    }
    if (event.key === 'Enter') {
      event.preventDefault();
      void this.search.executeResult();
      return;
    }
    if (event.key === 'Tab') {
      event.preventDefault();
      const idx = this.tabs.findIndex((t) => t.id === this.search.activeTab());
      const step = event.shiftKey ? -1 : 1;
      const next = this.tabs[(idx + step + this.tabs.length) % this.tabs.length];
      if (next) this.search.setTab(next.id);
    }
  }
}
