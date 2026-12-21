import {
  ChangeDetectionStrategy, Component, ElementRef, EnvironmentInjector, OnDestroy, OnInit,
  computed, effect, inject, input, output, signal, viewChild,
} from '@angular/core';
import { Router } from '@angular/router';
import { Ra8BundleService } from '../../core/bundles/ra8-bundle.service';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { WasmSessionService } from '../../core/wasm/wasm-session.service';
import { SearchEverywhereStore } from '../../core/search/search-everywhere.store';
import { BoardStore } from '../../core/stores/board.store';
import { ExecutionStore } from '../../core/stores/execution.store';
import { RecentElfStore } from '../../core/stores/recent-elf.store';
import { type RecentWorkspaceEntry, WorkspaceStore } from '../../core/stores/workspace.store';
import { VimStore } from '../../core/vim/vim.store';
import { type LaunchCommandItem, filterLaunchCommands, filterRecentWorkspaces } from '../../features/launch/launch-commands';
import { LaunchCommandListComponent } from '../../features/launch/launch-command-list.component';
import { LaunchIconComponent } from '../../features/launch/launch-icons.component';
import { LaunchNewWorkspaceDialogComponent, type NewWorkspacePayload } from '../../features/launch/launch-new-workspace-dialog.component';
import { LaunchWorkspaceListComponent } from '../../features/launch/launch-workspace-list.component';
import { createWorkspaceSession } from '../../features/launch/workspace-launch-actions';
import { StatusDotComponent } from '../../shared/ui/status-dot.component';
import { TonalButtonComponent } from '../../shared/ui/tonal-button.component';
import { pickBrowserFileWithHandle, readBlobBytes } from '../../shared/utils/file-picker';
import { CommandModeStore, formatShortcut, isEditableEventTarget } from '../../shell/command-mode.store';
import { OfflineElfBufferStore } from './offline-elf-buffer.store';
import { StartOfflinePanelComponent } from './start-offline-panel.component';
import { buildStartTabCommands, loadDismissedRecentElfIds, mergeRecentStartEntries, navigateAfterStartConnect, openStartRecentEntry, saveDismissedRecentElfIds } from './start-tab-helpers';

@Component({
  selector: 'app-start-tab',
  changeDetection: ChangeDetectionStrategy.OnPush,
  host: {
    '(window:keydown.enter)': 'onWindowEnter($event)',
    '(window:keydown.escape)': 'onWindowEscape($event)',
  },
  imports: [
    LaunchIconComponent,
    LaunchWorkspaceListComponent,
    LaunchCommandListComponent,
    LaunchNewWorkspaceDialogComponent,
    StartOfflinePanelComponent,
    StatusDotComponent,
    TonalButtonComponent,
  ],
  templateUrl: './start-tab.component.html',
  styleUrl: './start-tab.component.css',
})
export class StartTabComponent implements OnInit, OnDestroy {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly board = inject(BoardStore);
  protected readonly recentElf = inject(RecentElfStore);
  protected readonly offlineBuffer = inject(OfflineElfBufferStore);
  protected readonly wasm = inject(WasmSessionService);
  private readonly bundles = inject(Ra8BundleService);
  protected readonly cmdMode = inject(CommandModeStore);
  protected readonly searchEverywhere = inject(SearchEverywhereStore);
  protected readonly vim = inject(VimStore);
  private readonly router = inject(Router);
  private readonly injector = inject(EnvironmentInjector);

  public readonly dismissible = input<boolean>(true);
  public readonly dismissed = output<void>();

  private readonly searchInputEl = viewChild<ElementRef<HTMLInputElement>>('searchInputEl');
  private readonly workspaceListRef = viewChild(LaunchWorkspaceListComponent);

  protected readonly wsInput = signal<string>(this.rpc.serverUrl());
  protected readonly searchQuery = signal<string>('');
  protected readonly inCommandMode = signal<boolean>(false);
  protected readonly selectedIndex = signal<number>(0);
  protected readonly newDialogOpen = signal<boolean>(false);
  protected readonly dropActive = signal<boolean>(false);
  protected readonly dismissedRecentElfIds = signal<ReadonlySet<string>>(loadDismissedRecentElfIds());
  protected readonly commandChordLabel = formatShortcut({ mod: true, key: 'k' });

  protected readonly combinedRecents = computed<RecentWorkspaceEntry[]>(() =>
    mergeRecentStartEntries(
      this.workspace.recentWorkspaces(),
      this.recentElf.entries(),
      this.dismissedRecentElfIds()
    )
  );
  protected readonly filteredWorkspaces = computed(() =>
    filterRecentWorkspaces(this.combinedRecents(), this.searchQuery())
  );
  protected readonly commandSections = computed(() =>
    filterLaunchCommands(this.buildCommands(), this.searchQuery())
  );
  protected readonly flatCommands = computed(() =>
    this.commandSections().flatMap((section) => section.items)
  );

  constructor() {
    effect(() => {
      const lines = this.filteredWorkspaces().map((w) => `${w.name} ${w.targetModel ?? ''} ${w.path}`.trim());
      this.vim.updateLines(lines.length > 0 ? lines : [''], true);
    });
    effect(() => {
      if (!this.vim.enabled() || this.inCommandMode() || this.newDialogOpen()) return;
      const list = this.filteredWorkspaces();
      if (list.length === 0) return;
      this.selectedIndex.set(Math.max(0, Math.min(list.length - 1, this.vim.cursor().line)));
    });
    effect(() => {
      this.cmdMode.setRouteModalDismiss(this.newDialogOpen() ? () => this.newDialogOpen.set(false) : null);
    });
  }

  public ngOnInit(): void { void this.bootstrapQueryConnection(); }
  public ngOnDestroy(): void { this.cmdMode.setRouteModalDismiss(null); }
  protected onDismiss(): void { this.dismissed.emit(); }

  protected onWindowEscape(event: KeyboardEvent): void {
    if (event.defaultPrevented || this.cmdMode.hasOpenOverlay() || this.searchEverywhere.open() || this.newDialogOpen()) {
      return;
    }
    this.closeWorkspaceMenus();
    if (this.inCommandMode()) {
      event.preventDefault();
      this.exitCommandMode();
      this.searchInputEl()?.nativeElement.focus();
    }
  }

  protected onWindowEnter(event: KeyboardEvent): void {
    if (!this.vim.enabled() || this.vim.mode() !== 'normal' || this.inCommandMode() || this.newDialogOpen()) return;
    if (this.cmdMode.hasOpenOverlay() || this.searchEverywhere.open()) return;
    const target = event.target;
    if (isEditableEventTarget(target) || target instanceof HTMLButtonElement || target instanceof HTMLAnchorElement) return;
    const entry = this.filteredWorkspaces()[this.selectedIndex()];
    if (entry) {
      event.preventDefault();
      void this.openRecentWorkspace(entry);
    }
  }

  protected onSearchInput(event: Event): void {
    const target = event.target;
    if (!(target instanceof HTMLInputElement)) return;
    const val = target.value;
    if (!this.inCommandMode() && val.startsWith('>')) {
      this.inCommandMode.set(true);
      const rest = val.slice(1).replace(/^\s+/, '');
      this.searchQuery.set(rest);
      target.value = rest;
      this.selectedIndex.set(0);
      return;
    }
    this.searchQuery.set(val);
    this.selectedIndex.set(0);
  }

  protected onSearchKeyDown(event: KeyboardEvent): void {
    if (event.key === 'Escape' && this.inCommandMode()) {
      event.preventDefault();
      event.stopPropagation();
      this.exitCommandMode();
      return;
    }
    if (event.key === 'Backspace' && this.inCommandMode() && this.searchQuery().length === 0) {
      event.preventDefault();
      this.exitCommandMode();
      return;
    }
    const count = this.inCommandMode() ? this.flatCommands().length : this.filteredWorkspaces().length;
    if (count === 0) return;
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      this.selectedIndex.update((i) => (i + 1) % count);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      this.selectedIndex.update((i) => (i - 1 + count) % count);
    } else if (event.key === 'Enter') {
      event.preventDefault();
      this.executeActiveItem();
    }
  }

  protected exitCommandMode(): void {
    this.inCommandMode.set(false);
    this.searchQuery.set('');
    this.selectedIndex.set(0);
    const el = this.searchInputEl()?.nativeElement;
    if (el) el.value = '';
  }

  protected async debugElfFromPicker(): Promise<void> {
    const picked = await pickBrowserFileWithHandle({
      accept: '.elf,.axf,.ra8app,.bin',
      description: 'ARM Firmware ELF (.elf / .axf)',
      extensions: ['.elf', '.axf', '.ra8app', '.bin'],
    });
    if (!picked) return;
    const bytes = await readBlobBytes(picked.file);
    await this.offlineBuffer.loadOrBufferElf({ fileName: picked.file.name, bytes, handle: picked.handle });
  }

  protected onDropZoneDragOver(event: DragEvent): void {
    event.preventDefault();
    event.stopPropagation();
    this.dropActive.set(true);
  }

  protected onDropZoneDragLeave(event: DragEvent): void {
    event.stopPropagation();
    this.dropActive.set(false);
  }

  protected async onDropZoneDrop(event: DragEvent): Promise<void> {
    event.preventDefault();
    event.stopPropagation();
    this.dropActive.set(false);
    const { handleShellViewportDrop } = await import('../../shell/shell-drop-handler');
    await handleShellViewportDrop(event, {
      injector: this.injector,
      router: this.router,
      rpc: this.rpc,
      board: this.board,
      recentElf: this.recentElf,
      workspace: this.workspace,
    });
  }

  protected onWsInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.wsInput.set(event.target.value);
  }

  protected openWorkspacePicker(): void { void this.router.navigateByUrl('/open'); }
  protected openImportArchivePicker(): void { void this.router.navigateByUrl('/import'); }
  protected openConnectPage(): void { void this.router.navigateByUrl('/connect'); }
  protected connectNow(): void { void this.connectAndEnter(this.wsInput()); }
  protected async startBrowserWasm(): Promise<void> {
    if (await this.wasm.connectWasm()) await this.router.navigateByUrl('/debug');
  }
  protected async importRa8BundlePicker(): Promise<void> {
    const picked = await pickBrowserFileWithHandle({
      accept: '.ra8bundle', description: 'RA8 Bundle (.ra8bundle)', extensions: ['.ra8bundle'],
    });
    if (picked) await this.bundles.importBundleBytes(await readBlobBytes(picked.file), picked.file.name);
  }
  protected takeControl(): void { void this.takeControlAndEnter(); }

  protected connectSavedHost(url: string): void {
    this.wsInput.set(url);
    void this.connectAndEnter(url);
  }

  protected async onWorkspaceCreated(payload: NewWorkspacePayload): Promise<void> {
    this.wsInput.set(payload.wsUrl);
    this.newDialogOpen.set(false);
    this.selectedIndex.set(0);
    const { targetRoute } = await createWorkspaceSession(payload, {
      rpc: this.rpc,
      board: this.board,
      workspace: this.workspace,
      recentElf: this.recentElf,
    });
    if (targetRoute) await this.router.navigateByUrl(targetRoute);
  }

  protected async openRecentWorkspace(entry: RecentWorkspaceEntry): Promise<void> {
    this.wsInput.set(entry.wsUrl);
    await openStartRecentEntry(entry, {
      rpc: this.rpc,
      workspace: this.workspace,
      recentElf: this.recentElf,
      router: this.router,
      onConnected: (url) => this.recordConnected(url),
    });
  }

  protected onTogglePinRecent(id: string): void {
    if (this.workspace.recentWorkspaces().some((w) => w.id === id)) {
      this.workspace.togglePinWorkspace(id);
      return;
    }
    const synthetic = this.combinedRecents().find((w) => w.id === id);
    if (synthetic) this.workspace.recordRecentWorkspace({ ...synthetic, pinned: true });
  }

  protected onRemoveRecent(id: string): void {
    this.workspace.removeWorkspace(id);
    if (!id.startsWith('elf:')) return;
    const match = this.recentElf.findMatchingEntry(id.slice(4));
    if (match) this.dismissedRecentElfIds.update((prev) => {
      const next = new Set([...prev, match.id]); saveDismissedRecentElfIds(next); return next;
    });
  }

  protected runCommandItem(item: LaunchCommandItem): void { this.exitCommandMode(); void item.run(); }
  protected closeWorkspaceMenus(): void { this.workspaceListRef()?.closeMenus(); }

  private async bootstrapQueryConnection(): Promise<void> {
    const queryUrl = await this.rpc.connectFromQuerySearch();
    if (!queryUrl) return;
    this.wsInput.set(queryUrl);
    if (this.rpc.isConnected()) this.recordConnected(queryUrl);
  }

  private executeActiveItem(): void {
    if (this.inCommandMode()) {
      const cmd = this.flatCommands()[this.selectedIndex()] ?? this.flatCommands()[0];
      if (cmd) this.runCommandItem(cmd);
      return;
    }
    const entry = this.filteredWorkspaces()[this.selectedIndex()] ?? this.filteredWorkspaces()[0];
    if (entry) void this.openRecentWorkspace(entry);
  }

  private async connectAndEnter(url: string): Promise<void> {
    const ok = await this.rpc.connect(url);
    if (!ok) return;
    this.recordConnected(url);
    await navigateAfterStartConnect(this.rpc, this.workspace, this.router);
  }

  private async takeControlAndEnter(): Promise<void> {
    const targetUrl = this.rpc.lockConflictUrl() ?? this.wsInput();
    const ok = await this.rpc.takeControl(targetUrl);
    if (!ok) return;
    this.recordConnected(targetUrl);
    await navigateAfterStartConnect(this.rpc, this.workspace, this.router);
  }

  private recordConnected(url: string): void {
    this.workspace.addSavedHost(url);
    if (this.router.url.startsWith('/launch') || this.router.url === '/') {
      void this.execution.refreshClock();
    }
  }

  private buildCommands(): LaunchCommandItem[] {
    return buildStartTabCommands({
      commandChordLabel: this.commandChordLabel,
      openNewDialog: () => this.newDialogOpen.set(true),
      openWorkspacePicker: () => this.openWorkspacePicker(),
      openImportPicker: () => this.openImportArchivePicker(),
      openConnectPage: () => this.openConnectPage(),
      router: this.router,
      cmdMode: this.cmdMode,
      searchEverywhere: this.searchEverywhere,
      vim: this.vim,
    });
  }
}
