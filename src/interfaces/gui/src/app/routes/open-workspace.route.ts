import { ChangeDetectionStrategy, Component, OnInit, computed, effect, inject, signal, untracked } from '@angular/core';
import { ActivatedRoute, Router } from '@angular/router';
import { type BoardPreset, Core, OFFICIAL_BOARD_PRESETS, type WorkspaceEntry } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { BoardStore } from '../core/stores/board.store';
import { ExecutionStore } from '../core/stores/execution.store';
import type { RecentElfEntry } from '../core/stores/recent-elf-db';
import { RecentElfStore, readWorkspaceFileFully } from '../core/stores/recent-elf.store';
import { RemoteHostsStore } from '../core/stores/remote-hosts.store';
import { WorkspaceEditorStore } from '../core/stores/workspace-editor.store';
import { type RecentWorkspaceEntry, WorkspaceStore } from '../core/stores/workspace.store';
import { canPickLocalDirectory } from '../core/stores/local-workspace.service';
import { formatByteSize } from '../features/bundles/bundle-summary';
import { buildHostSelectOptions, resolveSelectedHostValue } from '../features/launch/host-select-options';
import { type StagedBoardArtifact, type StagedElfArtifact, parseArtifactForStaging } from '../features/launch/launch-artifact';
import { formatRelativeTime } from '../features/launch/launch-commands';
import { LaunchIconComponent } from '../features/launch/launch-icons.component';
import { commitStagedBoard, commitStagedElf, decideRemoteWorkspaceOpen } from '../features/launch/open-workspace-helpers';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../shared/ui/status-dot.component';
import { type BrowserFileHandleLike, pickBrowserFileWithHandle, readBlobBytes } from '../shared/utils/file-picker';

export type { StagedBoardArtifact, StagedElfArtifact };
export type OpenBrowserFilter = 'all' | 'folders' | 'elf' | 'board';

@Component({
  selector: 'app-open-workspace-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [LaunchIconComponent, SectionKickerComponent, StatusDotComponent],
  templateUrl: './open-workspace.route.html',
  styleUrl: './open-workspace.route.css',
})
export class OpenWorkspaceRouteComponent implements OnInit {
  private readonly router = inject(Router);
  private readonly route = inject(ActivatedRoute);
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly board = inject(BoardStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly remoteHosts = inject(RemoteHostsStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly workspaceEditor = inject(WorkspaceEditorStore);
  protected readonly recentElf = inject(RecentElfStore);

  private stagedHandle: BrowserFileHandleLike | null = null;
  private stagedWorkspacePath: string | null = null;
  private wsUrlManuallyEdited = false;
  private pendingFileParam: string | null = null;

  protected readonly currentDir = signal<string>('.');
  protected readonly pathQuery = signal<string>('');
  protected readonly activeFilter = signal<OpenBrowserFilter>('all');
  protected readonly loadingDir = signal<boolean>(false);
  protected readonly opening = signal<boolean>(false);
  protected readonly remoteEntries = signal<WorkspaceEntry[]>([]);
  protected readonly stagedElf = signal<StagedElfArtifact | null>(null);
  protected readonly stagedBoard = signal<StagedBoardArtifact | null>(null);
  protected readonly validationError = signal<string | null>(null);
  protected readonly errorKind = signal<'artifact' | 'connection' | 'workspace'>('artifact');
  protected readonly wsUrl = signal<string>(this.rpc.serverUrl());
  protected readonly selectedBoardId = signal<string>(OFFICIAL_BOARD_PRESETS[0]!.id);
  protected readonly selectedCore = signal<Core>(Core.Cpu0);
  protected readonly breakAtMain = signal<boolean>(false);

  protected readonly allBoards = computed<BoardPreset[]>(() => [...OFFICIAL_BOARD_PRESETS, ...this.board.savedBoards()]);
  protected readonly hostSelectOptions = computed(() => buildHostSelectOptions(this.rpc.isConnected(), this.rpc.serverUrl(), this.remoteHosts.profiles()));
  protected readonly selectedHostOptionValue = computed(() => resolveSelectedHostValue(this.wsUrl(), this.hostSelectOptions()));

  protected readonly filteredEntries = computed<WorkspaceEntry[]>(() => {
    const filter = this.activeFilter();
    const query = this.pathQuery().trim().toLowerCase();
    const items = [...this.remoteEntries()].sort((a, b) => {
      const aDir = a.kind === 'directory' ? 0 : 1;
      const bDir = b.kind === 'directory' ? 0 : 1;
      return aDir !== bDir ? aDir - bDir : a.name.localeCompare(b.name);
    });
    return items.filter((entry) => {
      if (this.isRootDir() && !query.startsWith('.') && /^\.(?:ra8-|zig-cache$|git$)/.test(entry.name)) return false;
      if (query && !entry.name.toLowerCase().includes(query)) return false;
      if (filter === 'folders') return entry.kind === 'directory';
      if (filter === 'elf') return entry.kind === 'directory' || /\.(elf|axf|ra8app)$/i.test(entry.name);
      if (filter === 'board') return entry.kind === 'directory' || /\.board$/i.test(entry.name);
      return true;
    });
  });

  protected readonly recentElfRows = computed<RecentElfEntry[]>(() => this.recentElf.entries().slice(0, 6));
  protected readonly recentArtifactRows = computed<RecentWorkspaceEntry[]>(() => this.workspace.recentWorkspaces().slice(0, 6));
  protected readonly canPickLocalDir = canPickLocalDirectory();
  protected readonly workspaceStatusLabel = computed<string>(() => {
    if (this.workspace.hasWorkspaceCap()) return 'Workspace Ready';
    if (this.rpc.isWasmMode()) return 'Browser WASM (No Host Workspace)';
    return this.rpc.isConnected() ? 'Connected (No Host Workspace)' : 'Offline';
  });
  protected readonly connectTargetUrl = computed<string>(() => {
    const raw = this.wsUrl().trim();
    return /^wss?:\/\//i.test(raw) ? raw : 'ws://127.0.0.1:4567';
  });
  protected readonly canSubmit = computed<boolean>(() => !this.opening() && (this.stagedElf() !== null || this.stagedBoard() !== null));

  constructor() {
    effect(() => {
      const connected = this.rpc.isConnected();
      const serverUrl = this.rpc.serverUrl();
      if (!this.wsUrlManuallyEdited && (connected || serverUrl)) {
        this.wsUrl.set(serverUrl);
      }
    });

    effect(() => {
      const canBrowse = this.workspace.hasWorkspaceCap();
      const dir = this.currentDir();
      if (canBrowse) {
        untracked(() => {
          void this.refreshDirectory(dir);
          if (this.pendingFileParam) {
            const target = this.pendingFileParam;
            this.pendingFileParam = null;
            void this.openWorkspacePath(target);
          }
        });
      }
    });
  }

  public ngOnInit(): void {
    const currentUrl = this.rpc.serverUrl();
    if (currentUrl) this.wsUrl.set(currentUrl);
    const activePreset = this.board.selectedPreset();
    if (activePreset) this.selectedBoardId.set(activePreset.id);
    this.pendingFileParam = this.route.snapshot.queryParamMap.get('file')?.trim() ?? null;
    void this.bootstrapConnection();
  }

  protected goBack(): void { void this.router.navigateByUrl('/launch'); }
  protected openWorkspaceEditor(): void { void this.router.navigateByUrl('/editor'); }
  protected async openScratchWorkspace(): Promise<void> {
    await this.workspaceEditor.openScratchWorkspace();
    await this.router.navigateByUrl('/editor');
  }
  protected async openLocalFolderWorkspace(): Promise<void> {
    if (await this.workspaceEditor.openLocalFolderWorkspace()) await this.router.navigateByUrl('/editor');
  }
  protected async connectTargetHost(): Promise<void> {
    const targetUrl = this.connectTargetUrl();
    const ok = await this.rpc.connect(targetUrl);
    if (ok) {
      this.workspace.addSavedHost(targetUrl);
      this.validationError.set(null);
      if (this.workspace.hasWorkspaceCap()) await this.refreshDirectory(this.currentDir());
    }
  }
  protected onPathInput(e: Event): void { if (e.target instanceof HTMLInputElement) this.pathQuery.set(e.target.value); }
  protected onBoardSelect(e: Event): void { if (e.target instanceof HTMLSelectElement) this.selectedBoardId.set(e.target.value); }
  protected onBreakToggle(e: Event): void { if (e.target instanceof HTMLInputElement) this.breakAtMain.set(e.target.checked); }
  protected formatBytes(bytes: number): string { return formatByteSize(bytes); }
  protected formatAge(iso: string): string { return formatRelativeTime(iso); }
  protected openRecentElf(entry: RecentElfEntry): void { void this.recentElf.openRecent(entry); }

  protected onWsUrlInput(e: Event): void { if (e.target instanceof HTMLInputElement) { this.wsUrlManuallyEdited = true; this.wsUrl.set(e.target.value); } }
  protected onHostPresetSelect(e: Event): void { if (e.target instanceof HTMLSelectElement && e.target.value) { this.wsUrlManuallyEdited = true; this.wsUrl.set(e.target.value); } }

  protected onPathKeyDown(event: KeyboardEvent): void {
    if (event.key !== 'Enter') return;
    const raw = this.pathQuery().trim();
    if (!raw || !this.workspace.hasWorkspaceCap()) return;
    event.preventDefault();
    void this.openWorkspacePath(raw);
  }

  protected isRootDir(): boolean {
    const d = this.currentDir().trim();
    return d === '' || d === '.';
  }

  protected goUpDirectory(): void {
    const cur = this.currentDir().replace(/\/+$/, '');
    if (!cur || cur === '.') return;
    const idx = cur.lastIndexOf('/');
    this.currentDir.set(idx > 0 ? cur.slice(0, idx) : '.');
  }

  protected async refreshDirectory(dir = this.currentDir()): Promise<void> {
    if (!this.workspace.hasWorkspaceCap()) return;
    this.loadingDir.set(true);
    try {
      const collected: WorkspaceEntry[] = [];
      let offset = 0;
      while (true) {
        const page = await this.workspace.listWorkspace(dir, offset, 64);
        if (!page) break;
        collected.push(...page.entries);
        if (!page.more || page.count <= 0) break;
        offset += page.count;
      }
      this.remoteEntries.set(collected);
    } finally {
      this.loadingDir.set(false);
    }
  }

  protected async openEntry(entry: WorkspaceEntry): Promise<void> {
    const nextPath = this.isRootDir() ? entry.name : `${this.currentDir()}/${entry.name}`;
    if (entry.kind === 'directory') {
      this.currentDir.set(nextPath);
      return;
    }
    await this.openWorkspacePath(nextPath);
  }

  protected async openWorkspacePath(rawPath: string): Promise<void> {
    const decision = await decideRemoteWorkspaceOpen(rawPath, this.rpc.activeClient);
    if (decision.kind === 'error') {
      this.stagedElf.set(null);
      this.stagedBoard.set(null);
      this.errorKind.set('workspace'); this.validationError.set(decision.error);
      return;
    }
    if (decision.kind === 'stage-artifact') {
      await this.stageRemoteWorkspaceArtifact(decision.fileName, decision.cleanPath);
      return;
    }
    this.validationError.set(null);
    const tab = await this.workspaceEditor.openFile(decision.cleanPath);
    if (tab) {
      await this.router.navigateByUrl('/editor');
    } else if (this.workspaceEditor.fileError()) {
      this.errorKind.set('workspace'); this.validationError.set(this.workspaceEditor.fileError());
    }
  }

  protected async browseLocalFile(): Promise<void> {
    const picked = await pickBrowserFileWithHandle({
      accept: '.elf,.axf,.ra8app,.board',
      description: 'ARM Firmware (.elf / .axf / .ra8app) or Board Profile (.board)',
      extensions: ['.elf', '.axf', '.ra8app', '.board'],
    });
    if (!picked) return;
    this.stagedHandle = picked.handle;
    this.stagedWorkspacePath = null;
    this.stageArtifactBytes(picked.file.name, picked.file.name, await readBlobBytes(picked.file));
  }

  protected async onFallbackFileSelected(event: Event): Promise<void> {
    const input = event.target;
    if (!(input instanceof HTMLInputElement)) return;
    const file = input.files?.[0];
    input.value = '';
    if (!file) return;
    this.stagedHandle = null;
    this.stagedWorkspacePath = null;
    this.stageArtifactBytes(file.name, file.name, await readBlobBytes(file));
  }

  protected stageArtifactBytes(fileName: string, sourcePath: string, bytes: Uint8Array): void {
    const res = parseArtifactForStaging(fileName, sourcePath, bytes);
    if (res.kind === 'error') {
      this.stagedElf.set(null);
      this.stagedBoard.set(null);
      this.errorKind.set('artifact'); this.validationError.set(res.error);
      return;
    }
    this.validationError.set(null);
    if (res.kind === 'board') {
      this.stagedElf.set(null);
      this.stagedBoard.set(res.board);
    } else {
      this.stagedBoard.set(null);
      this.stagedElf.set(res.elf);
    }
  }

  protected async openStagedArtifact(): Promise<void> {
    const elf = this.stagedElf();
    const brd = this.stagedBoard();
    if ((!elf && !brd) || this.opening()) return;
    this.opening.set(true);
    try {
      const targetUrl = this.wsUrl().trim() || 'ws://127.0.0.1:4567';
      if (!this.rpc.isConnected() || this.rpc.serverUrl() !== targetUrl) {
        await this.rpc.connect(targetUrl);
      }
      if (!this.rpc.isConnected()) {
        this.errorKind.set('connection'); this.validationError.set(this.rpc.errorMessage() ?? `Unable to connect to ${targetUrl}`);
        return;
      }
      const preset =
        this.board.selectBoardPreset(this.selectedBoardId()) ??
        this.allBoards().find((p) => p.id === this.selectedBoardId()) ??
        OFFICIAL_BOARD_PRESETS[0]!;
      if (brd) {
        if (await commitStagedBoard(brd, preset, targetUrl, this.board, this.workspace)) {
          await this.router.navigateByUrl('/hardware');
        }
        return;
      }
      if (elf) {
        const ok = await commitStagedElf(elf, preset, {
          targetUrl,
          core: this.selectedCore(),
          breakAtMain: this.breakAtMain(),
          handle: this.stagedHandle,
          workspacePath: this.stagedWorkspacePath,
          board: this.board,
          recentElf: this.recentElf,
          workspace: this.workspace,
        });
        if (ok) await this.router.navigateByUrl('/debug');
        else { this.errorKind.set('artifact'); this.validationError.set(this.rpc.errorMessage() ?? `Failed to load ${elf.name}`); }
      }
    } finally {
      this.opening.set(false);
    }
  }

  private async bootstrapConnection(): Promise<void> {
    const queryUrl = await this.rpc.connectFromQuerySearch();
    if (queryUrl) {
      if (!this.wsUrlManuallyEdited) this.wsUrl.set(queryUrl);
      if (this.rpc.isConnected()) this.workspace.addSavedHost(queryUrl);
    }
    if (this.workspace.hasWorkspaceCap()) await this.refreshDirectory(this.currentDir());
  }

  private async stageRemoteWorkspaceArtifact(fileName: string, cleanPath: string): Promise<void> {
    const bytes = await readWorkspaceFileFully(this.workspace, cleanPath);
    if (!bytes) {
      this.errorKind.set('workspace'); this.validationError.set(this.rpc.errorMessage() ?? `Failed to read ${cleanPath}`);
      return;
    }
    this.stagedHandle = null;
    this.stagedWorkspacePath = cleanPath;
    this.stageArtifactBytes(fileName, cleanPath, bytes);
  }
}
