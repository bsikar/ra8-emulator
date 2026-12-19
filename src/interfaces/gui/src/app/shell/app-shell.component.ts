import {
  ChangeDetectionStrategy, Component, ElementRef, EnvironmentInjector, OnDestroy, OnInit,
  computed, effect, inject, signal, untracked, viewChild,
} from '@angular/core';
import { NavigationEnd, Router, RouterOutlet } from '@angular/router';
import { SwUpdate } from '@angular/service-worker';
import { CAP_ARTIFACTS, CAP_RECOVERY, CAP_TARGETS } from 'ra8-rpc-client';
import { filter } from 'rxjs/operators';
import { ExtensionStore } from '../core/extensions/extension.store';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { loadActiveSessionObserve, loadActiveSessionWsUrl } from '../core/rpc/ws-connection-helpers';
import { SearchEverywhereStore } from '../core/search/search-everywhere.store';
import { BoardStore } from '../core/stores/board.store';
import { CustodianStore } from '../core/stores/custodian.store';
import { ExecutionStore } from '../core/stores/execution.store';
import { PreferencesStore } from '../core/stores/preferences.store';
import type { RecentElfEntry } from '../core/stores/recent-elf-db';
import { RecentElfStore } from '../core/stores/recent-elf.store';
import { WorkspaceEditorStore } from '../core/stores/workspace-editor.store';
import { WorkspaceExplorerStore } from '../core/stores/workspace-explorer.store';
import { WorkspaceStore } from '../core/stores/workspace.store';
import { VimStore } from '../core/vim/vim.store';
import { EditorSidebarComponent } from '../features/editor/editor-sidebar.component';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../shared/ui/status-dot.component';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';
import { toggleDocumentFullscreen } from '../shared/utils/fullscreen';
import { ActivityBarComponent } from '../workbench/activity-bar/activity-bar.component';
import { BoardLivePanelComponent } from '../workbench/board-live-panel/board-live-panel.component';
import { BottomDrawerAutoOpenService, BottomDrawerComponent } from '../workbench/bottom-drawer';
import { TopBarComponent } from '../workbench/top-bar/top-bar.component';
import { WorkbenchLayoutStore } from '../workbench/workbench-layout.store';
import { CommandModeStore, formatShortcut, isEditableEventTarget } from './command-mode.store';
import { CommandPaletteComponent } from './command-palette.component';
import { ConnectionPopoverComponent } from './connection-popover.component';
import { DropVeilComponent } from './drop-veil.component';
import { ExtensionsSheetComponent } from './extensions-sheet.component';
import { LabDrawerComponent } from '../features/custodian/lab-drawer.component';
import { SearchEverywhereComponent } from './search-everywhere.component';
import { SettingsModalComponent } from './settings-modal.component';
import { activityForWorkbenchRoute, buildShellCommandActions } from './shell-commands';
import { registerShellExHandlers, registerShellSearchProviders } from './shell-ide-bridge';
import { ToastRegionComponent } from './toast-region.component';

@Component({
  selector: 'app-shell',
  changeDetection: ChangeDetectionStrategy.OnPush,
  host: {
    '(window:keydown)': 'onWindowKeyDown($event)',
    '(window:keyup)': 'onWindowKeyUp($event)',
    '(window:blur)': 'onWindowBlur()',
    '(window:resize)': 'onWindowResize()',
    '(window:beforeunload)': 'onBeforeUnload($event)',
  },
  imports: [
    RouterOutlet, TopBarComponent, ActivityBarComponent, BottomDrawerComponent,
    BoardLivePanelComponent, EditorSidebarComponent, CommandPaletteComponent, ConnectionPopoverComponent,
    SearchEverywhereComponent, ExtensionsSheetComponent, SettingsModalComponent, DropVeilComponent,
    ToastRegionComponent, StatusDotComponent, SectionKickerComponent, TonalButtonComponent, LabDrawerComponent,
  ],
  templateUrl: './app-shell.component.html',
  styleUrl: './app-shell.component.css',
})
export class AppShellComponent implements OnInit, OnDestroy {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly board = inject(BoardStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly workspaceEditor = inject(WorkspaceEditorStore);
  protected readonly explorer = inject(WorkspaceExplorerStore);
  protected readonly recentElf = inject(RecentElfStore);
  protected readonly custodian = inject(CustodianStore);
  protected readonly prefs = inject(PreferencesStore);
  protected readonly cmdMode = inject(CommandModeStore);
  protected readonly searchEverywhere = inject(SearchEverywhereStore);
  protected readonly extStore = inject(ExtensionStore);
  protected readonly vim = inject(VimStore);
  protected readonly layout = inject(WorkbenchLayoutStore);
  protected readonly drawerAutoOpen = inject(BottomDrawerAutoOpenService);
  private readonly router = inject(Router);
  private readonly injector = inject(EnvironmentInjector);
  private readonly swUpdate = inject(SwUpdate, { optional: true });

  private readonly vimExInputEl = viewChild<ElementRef<HTMLInputElement>>('vimExInputEl');
  private readonly sidebarPaneEl = viewChild<ElementRef<HTMLElement>>('sidebarPaneEl');
  private cleanups: Array<() => void> = [];
  private resizingExplorer = false;
  private dragDepth = 0;

  protected readonly dragActive = signal<boolean>(false);
  protected readonly connectionPopoverOpen = signal<boolean>(false);
  protected readonly shortDrawerExpanded = signal<boolean>(false);
  protected readonly mobileMoreOpen = signal<boolean>(false);
  protected readonly activePath = signal<string>(this.router.url || '/launch');
  protected readonly viewportWidth = signal<number>(typeof window !== 'undefined' ? window.innerWidth : 1280);
  protected readonly viewportHeight = signal<number>(typeof window !== 'undefined' ? window.innerHeight : 800);

  protected readonly isMobileViewport = computed(() => this.viewportWidth() < 768);
  protected readonly isSidebarOverlayViewport = computed(() => this.viewportWidth() >= 768 && this.viewportWidth() < 960);
  protected readonly isRightAuxOverlayViewport = computed(() => this.viewportWidth() >= 768 && this.viewportWidth() < 1280);
  protected readonly isShortViewport = computed(() => this.viewportHeight() < 640);
  protected readonly suppressRightAuxPanel = computed(() => {
    const p = this.activePath().split('?')[0]?.split('#')[0] ?? '';
    const isRouteWithBoard = (p === '/debug' && this.prefs.prefs().workbenchLayout !== 'debugger') || p === '/hardware';
    const isFullPageFlow = p === '/launch' || p === '/open' || p === '/connect' || p === '/workspace/new' || p === '/import';
    return isRouteWithBoard || isFullPageFlow;
  });
  protected readonly showRightAuxPanel = computed(() => this.layout.rightAuxOpen() && !this.suppressRightAuxPanel());
  protected readonly hasOverlayBackdrop = computed(() =>
    !this.isMobileViewport() &&
    ((this.isSidebarOverlayViewport() && this.layout.sidebarOpen()) || (this.isRightAuxOverlayViewport() && this.showRightAuxPanel()))
  );

  protected readonly commandChordLabel = formatShortcut({ mod: true, key: 'k' });
  protected readonly explorerChordLabel = formatShortcut({ mod: true, key: 'b' });
  protected readonly drawerChordLabel = formatShortcut({ mod: true, key: 'j' });
  protected readonly rightAuxChordLabel = formatShortcut({ mod: true, alt: true, key: 'b' });
  protected readonly findChordLabel = formatShortcut({ mod: true, shift: true, key: 'f' });
  protected readonly saveChordLabel = formatShortcut({ mod: true, key: 's' });
  protected readonly reloadChordLabel = formatShortcut({ mod: true, key: 'r' });
  protected readonly extensionsChordLabel = formatShortcut({ mod: true, shift: true, key: 'x' });

  protected readonly coreSummary = computed(() => (this.execution.cpu1Attached() ? 'CPU0 · CPU1' : 'CPU0'));
  protected readonly statusTone = computed(() =>
    this.rpc.isConnected() ? ('nominal' as const) : this.rpc.errorMessage() ? ('fault' as const) : ('muted' as const)
  );
  protected readonly canShowRewind = computed(() => this.rpc.isConnected() && this.rpc.hasCapability(CAP_RECOVERY));
  protected readonly canShowTargets = computed(() => this.rpc.isConnected() && this.rpc.hasCapability(CAP_TARGETS));

  constructor() {
    this.explorer.shellMounted.set(true);
    effect(() => {
      this.cmdMode.updateContext({
        connected: this.rpc.isConnected(), sessionLoaded: this.rpc.sessionLoaded(), observeOnly: this.rpc.observeOnly(),
        running: this.execution.isRunning(), canReload: this.recentElf.canReload(),
        hasDirtyEditorTab: Boolean(this.workspaceEditor.activeTab()?.dirty),
        historySupported: this.rpc.hasCapability(CAP_RECOVERY), workspaceSupported: this.workspace.hasWorkspaceCap(),
        artifactsSupported: this.rpc.hasCapability(CAP_ARTIFACTS),
      });
    });
    effect(() => { this.syncCommands(this.recentElf.entries(), this.extStore.contributedCommands()); });
    effect(() => {
      const canBrowse = this.workspace.hasWorkspaceCap();
      void this.workspace.activeWorkspace()?.root;
      if (canBrowse) untracked(() => { void this.workspaceEditor.refreshTree(); });
    });
    effect(() => { if (this.explorer.dialogRequest()) untracked(() => this.layout.sidebarOpen.set(true)); });
    effect(() => { if (this.vim.mode() === 'command') queueMicrotask(() => this.vimExInputEl()?.nativeElement.focus()); });
    effect(() => { if (this.cmdMode.hasOpenOverlay() || this.searchEverywhere.open()) this.connectionPopoverOpen.set(false); });
    const routerSub = this.router.events
      .pipe(filter((evt): evt is NavigationEnd => evt instanceof NavigationEnd))
      .subscribe((evt) => this.handleRouteChange(evt.urlAfterRedirects));
    this.cleanups.push(() => routerSub.unsubscribe());
  }

  public ngOnInit(): void {
    this.handleRouteChange(this.router.url);
    const deps = {
      router: this.router, rpc: this.rpc, board: this.board, injector: this.injector,
      workspace: this.workspace, workspaceEditor: this.workspaceEditor, recentElf: this.recentElf,
      cmdMode: this.cmdMode, searchEverywhere: this.searchEverywhere, vim: this.vim,
    };
    this.cleanups.push(registerShellSearchProviders(deps), registerShellExHandlers(deps));
    this.extStore.setCommandExecutor((cmdId) => {
      const match = this.cmdMode.resolvedCommands().find((c) => c.action.id === cmdId);
      return Promise.resolve(match ? this.cmdMode.execute(match) : false);
    });
    this.syncCommands(this.recentElf.entries(), this.extStore.contributedCommands());
    if (this.swUpdate?.isEnabled) {
      const u = this.swUpdate.versionUpdates.subscribe((e) => { if (e.type === 'VERSION_READY') this.rpc.pushToast('App update ready — reload to apply.', 'neutral', 8000); });
      const r = this.swUpdate.unrecoverable.subscribe(() => { if (typeof window !== 'undefined') window.location.reload(); });
      this.cleanups.push(() => u.unsubscribe(), () => r.unsubscribe());
    }
    void this.bootInitialSession();
    if (typeof window !== 'undefined') {
      const probe = () => { if (document.visibilityState === 'visible') void this.rpc.probeLiveness(); };
      window.addEventListener('online', probe); document.addEventListener('visibilitychange', probe);
      this.cleanups.push(() => { window.removeEventListener('online', probe); document.removeEventListener('visibilitychange', probe); });
    }
  }

  private async bootInitialSession(): Promise<void> {
    if (typeof window !== 'undefined' && window.location.hash.startsWith('#ra8bundle=')) {
      const { Ra8BundleService } = await import('../core/bundles/ra8-bundle.service');
      if (await this.injector.get(Ra8BundleService).tryLoadFromLocationHash()) return;
    }
    const sp = typeof window !== 'undefined' ? new URLSearchParams(window.location.search) : null;
    if (sp && (sp.get('mode') === 'wasm' || sp.get('wasm') === '1')) {
      const { WasmSessionService } = await import('../core/wasm/wasm-session.service');
      await this.injector.get(WasmSessionService).connectWasm(); return;
    }
    const url = await this.rpc.connectFromQuerySearch();
    if (url && this.rpc.isConnected()) { this.workspace.addSavedHost(url); return; }
    const saved = !url && !this.rpc.isConnected() ? loadActiveSessionWsUrl() : null;
    if (saved) await this.rpc.connect(saved, true, { observeOnly: loadActiveSessionObserve() });
  }
  public ngOnDestroy(): void {
    this.explorer.shellMounted.set(false); this.cleanups.forEach((fn) => fn()); this.cleanups = [];
  }

  protected onBeforeUnload(event: BeforeUnloadEvent): void {
    if (this.workspaceEditor.hasDirtyTabs()) { event.preventDefault(); event.returnValue = ''; }
  }

  protected onWindowResize(): void {
    if (typeof window === 'undefined') return;
    this.viewportWidth.set(window.innerWidth);
    this.viewportHeight.set(window.innerHeight);
    if (window.innerWidth < 1280 && this.layout.sidebarOpen() && this.layout.rightAuxOpen()) {
      this.layout.rightAuxOpen.set(false);
    }
    if (window.innerHeight >= 640) this.shortDrawerExpanded.set(false);
    if (window.innerWidth >= 768) this.mobileMoreOpen.set(false);
  }

  protected onWindowKeyDown(event: KeyboardEvent): void {
    if (event.ctrlKey && event.metaKey && event.key.toLowerCase() === 'f') { event.preventDefault(); void this.toggleFullScreen(); return; }
    if (this.connectionPopoverOpen() && event.key === 'Escape') { event.preventDefault(); this.connectionPopoverOpen.set(false); return; }
    if (!isEditableEventTarget(event.target) || this.searchEverywhere.open()) this.searchEverywhere.handleWindowKeyDown(event);
    if (this.searchEverywhere.open() && event.key === 'Escape') { event.preventDefault(); this.searchEverywhere.closeSearch(); return; }
    const vimNum = this.vim.enabled() && !event.metaKey && !event.ctrlKey && !event.altKey && /^[1-6]$/.test(event.key);
    if (!vimNum && this.cmdMode.handleKeyDown(event)) return;
    if (this.cmdMode.hasOpenOverlay() || this.searchEverywhere.open()) return;
    const target = event.target;
    if (target instanceof HTMLElement && target.dataset['testid'] === 'vim-ex-input') {
      if (event.key === 'Enter' || event.key === 'Escape' || (event.key === 'Backspace' && this.vim.commandBuffer().length === 0)) {
        event.preventDefault(); this.vim.handleKeyDown({ key: event.key });
      }
      return;
    }
    if (isEditableEventTarget(target)) return;
    const res = this.vim.handleKeyDown(
      { key: event.key, ctrlKey: event.ctrlKey, shiftKey: event.shiftKey, altKey: event.altKey, metaKey: event.metaKey },
      { allowColonWhenDisabled: true }
    );
    if (res.handled) event.preventDefault();
  }

  protected onWindowKeyUp(event: KeyboardEvent): void { if (!this.searchEverywhere.open()) this.searchEverywhere.handleWindowKeyUp(event); }
  protected onWindowBlur(): void { this.searchEverywhere.resetDoubleShift(); }
  protected closeShellMenus(): void {
    this.cmdMode.activeMenu.set(null); this.cmdMode.menuDropdownOpen.set(false);
    this.connectionPopoverOpen.set(false); this.mobileMoreOpen.set(false);
  }
  protected closeCompactOverlays(): void { this.layout.sidebarOpen.set(false); this.layout.rightAuxOpen.set(false); }

  protected onExplorerResizeDown(event: PointerEvent): void {
    if (event.button !== 0) return;
    event.preventDefault(); this.resizingExplorer = true;
    const el = event.currentTarget;
    if (el instanceof HTMLElement && typeof el.setPointerCapture === 'function') el.setPointerCapture(event.pointerId);
    this.updateSidebarWidth(event.clientX);
  }
  protected onExplorerResizeMove(event: PointerEvent): void { if (this.resizingExplorer) this.updateSidebarWidth(event.clientX); }
  protected onExplorerResizeUp(event: PointerEvent): void {
    if (!this.resizingExplorer) return;
    this.resizingExplorer = false;
    const el = event.currentTarget;
    if (el instanceof HTMLElement && typeof el.releasePointerCapture === 'function') {
      try { el.releasePointerCapture(event.pointerId); } catch (err) { void err; }
    }
  }

  protected onVimExInput(event: Event): void { if (event.target instanceof HTMLInputElement) this.vim.openCommandMode(event.target.value); }
  protected onDragEnter(event: DragEvent): void { event.preventDefault(); this.dragDepth++; this.dragActive.set(true); }
  protected onDragOver(event: DragEvent): void { event.preventDefault(); this.dragActive.set(true); }
  protected onDragLeave(): void { this.dragDepth = Math.max(0, this.dragDepth - 1); if (this.dragDepth === 0) this.dragActive.set(false); }

  protected async onDrop(event: DragEvent): Promise<void> {
    event.preventDefault(); this.dragDepth = 0; this.dragActive.set(false);
    const { handleShellViewportDrop } = await import('./shell-drop-handler');
    await handleShellViewportDrop(event, {
      injector: this.injector, router: this.router, rpc: this.rpc,
      board: this.board, recentElf: this.recentElf, workspace: this.workspace,
    });
  }

  protected openConnectRoute(): void { void this.router.navigateByUrl('/connect'); }
  protected openArtifactRoute(): void { void this.router.navigateByUrl('/open'); }
  protected toggleConnectionPopover(): void { this.connectionPopoverOpen.update((v) => !v); }
  protected toggleRunPause(): void { if (this.execution.isRunning()) void this.execution.pause(); else void this.execution.run(); }

  protected navigateMobile(route: string): void {
    this.mobileMoreOpen.set(false); this.layout.bottomDrawerOpen.set(false);
    this.layout.sidebarOpen.set(false); this.layout.rightAuxOpen.set(false);
    void this.router.navigateByUrl(route);
  }
  protected openMobileMonitor(): void {
    this.mobileMoreOpen.set(false); this.layout.sidebarOpen.set(false);
    this.layout.rightAuxOpen.set(false); this.layout.openBottomDrawer('console');
  }
  protected isMobilePath(prefix: string): boolean { return this.activePath().startsWith(prefix); }

  protected async toggleFullScreen(): Promise<void> {
    const res = await toggleDocumentFullscreen();
    if (res.error) this.rpc.pushToast(`Full Screen: ${res.error}`, 'neutral');
  }

  private handleRouteChange(url: string): void {
    this.activePath.set(url || '/launch');
    const cleanPath = (url || '/launch').split('?')[0]?.split('#')[0] ?? '/launch';
    if (cleanPath === '/launch' && !this.workspace.hasWorkspaceCap()) this.layout.sidebarOpen.set(false);
    else if (cleanPath === '/editor' && this.viewportWidth() >= 960) this.layout.sidebarOpen.set(true);
    this.cmdMode.updateContext({ activePath: url });
    this.explorer.setRoutePath(url);
    this.layout.recordCenterRoute(url);
    const activity = activityForWorkbenchRoute(url);
    if (activity) this.layout.activeActivity.set(activity);
  }

  private updateSidebarWidth(clientX: number): void {
    const left = this.sidebarPaneEl()?.nativeElement.getBoundingClientRect().left ?? 44;
    this.explorer.setPanelWidth(clientX - left);
  }

  private syncCommands(recentElfs: readonly RecentElfEntry[], extCmds: ReturnType<ExtensionStore['contributedCommands']>): void {
    const actions = buildShellCommandActions(
      {
        navigateByUrl: (url) => this.router.navigateByUrl(url),
        reloadActiveElf: () => this.recentElf.reloadActiveElf(),
        openRecentElf: (entry) => this.recentElf.openRecent(entry),
        toggleFullScreen: () => this.toggleFullScreen(),
        toggleExplorer: () => this.layout.toggleSidebar(),
        toggleSidebar: () => this.layout.toggleSidebar(),
        toggleBottomDrawer: () => this.layout.toggleBottomDrawer(),
        openConsoleDrawer: () => this.layout.openBottomDrawer('console'),
        toggleRightAux: () => this.layout.toggleRightAux(),
        newWorkspaceFile: () => this.explorer.requestDialog({ kind: 'new-file', targetPath: '', targetKind: 'root' }),
        newWorkspaceFolder: () => this.explorer.requestDialog({ kind: 'new-folder', targetPath: '', targetKind: 'root' }),
        saveActiveEditorFile: () => this.workspaceEditor.saveTab(),
        openSearchEverywhere: () => this.searchEverywhere.openSearch(),
        openFindInWorkspace: () => this.searchEverywhere.openSearch('text'),
        openExtensions: () => this.cmdMode.extensionsOpen.set(true),
        toggleVim: () => this.vim.toggleEnabled(),
        toggleRunPause: () => this.toggleRunPause(),
        stepOver: () => this.execution.stepOver(),
        stepInto: () => this.execution.step(),
        stepOut: () => this.execution.stepOut(),
        resetTarget: () => this.execution.resetImage(),
        openSettings: () => this.cmdMode.settingsOpen.set(true),
        openHelp: () => this.cmdMode.helpOpen.set(true),
        disconnectSession: () => this.rpc.disconnect(true),
        executeExtensionCommand: (command) => this.extStore.executeContributedCommand(command),
      },
      recentElfs, extCmds
    );
    this.cmdMode.registerActions(actions);
  }
}
