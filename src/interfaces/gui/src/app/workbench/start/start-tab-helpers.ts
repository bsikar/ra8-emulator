import type { Router } from '@angular/router';
import type { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import type { RecentElfEntry } from '../../core/stores/recent-elf-db';
import type { RecentElfStore } from '../../core/stores/recent-elf.store';
import type { RecentWorkspaceEntry, WorkspaceStore } from '../../core/stores/workspace.store';
import { type LaunchCommandItem, buildLaunchCommands } from '../../features/launch/launch-commands';
import type { SearchEverywhereStore } from '../../core/search/search-everywhere.store';
import type { VimStore } from '../../core/vim/vim.store';
import type { CommandModeStore } from '../../shell/command-mode.store';

const DISMISSED_ELFS_KEY = 'ra8.dismissedRecentElfs.v1';

export function loadDismissedRecentElfIds(): ReadonlySet<string> {
  if (typeof localStorage === 'undefined') return new Set();
  try {
    const raw = JSON.parse(localStorage.getItem(DISMISSED_ELFS_KEY) ?? '[]');
    return Array.isArray(raw) ? new Set(raw.filter((v): v is string => typeof v === 'string')) : new Set();
  } catch { return new Set(); }
}

export function saveDismissedRecentElfIds(ids: ReadonlySet<string>): void {
  if (typeof localStorage === 'undefined') return;
  try { localStorage.setItem(DISMISSED_ELFS_KEY, JSON.stringify([...ids])); } catch (err) { void err; }
}

/** Merge workspace recent entries with unrepresented recent ELF entries for the Start Recent list. */
export function mergeRecentStartEntries(
  workspaces: readonly RecentWorkspaceEntry[],
  recentElfs: readonly RecentElfEntry[],
  hiddenElfIds: ReadonlySet<string>
): RecentWorkspaceEntry[] {
  const seenIds = new Set(workspaces.map((w) => w.id));
  const extraElfs: RecentWorkspaceEntry[] = [];
  for (const elf of recentElfs) {
    const elfId = `elf:${elf.fileName}`;
    if (seenIds.has(elfId) || hiddenElfIds.has(elf.id)) continue;
    seenIds.add(elfId);
    extraElfs.push({
      id: elfId,
      name: elf.fileName.replace(/\.(elf|axf|ra8app)$/i, ''),
      path: elf.workspacePath ?? elf.fileName,
      wsUrl: elf.wsUrl,
      pinned: false,
      lastOpenedIso: elf.openedAtIso,
      modeLabel: 'Recent ELF',
      artifactSummary: elf.fileName,
    });
  }
  return [...workspaces, ...extraElfs];
}

export interface StartRecentOpenDeps {
  rpc: RpcConnectionStore;
  workspace: WorkspaceStore;
  recentElf: RecentElfStore;
  router: Router;
  onConnected: (wsUrl: string) => void;
}

/** Open a recent workspace or ELF entry, connecting and routing to `/debug` or `/editor`. */
export async function openStartRecentEntry(
  entry: RecentWorkspaceEntry,
  deps: StartRecentOpenDeps
): Promise<boolean> {
  if (entry.id.startsWith('elf:')) {
    const recent = deps.recentElf.findMatchingEntry(entry.artifactSummary ?? entry.name, entry.path);
    if (recent && (await deps.recentElf.openRecent(recent))) {
      deps.workspace.recordRecentWorkspace({ ...entry });
      return true;
    }
  }
  deps.workspace.recordRecentWorkspace({ ...entry });
  const ok = await deps.rpc.connect(entry.wsUrl);
  if (!ok) return false;
  deps.onConnected(entry.wsUrl);
  if (!entry.id.startsWith('elf:') && !entry.id.startsWith('brd:') && !entry.id.startsWith('arc:')) {
    await deps.workspace.openWorkspace({
      id: entry.id.startsWith('ws-') ? entry.id : '',
      root: entry.path,
    });
  }
  await navigateAfterStartConnect(deps.rpc, deps.workspace, deps.router);
  return true;
}

/** Route to `/debug` when a session is loaded, or `/editor` when workspace browsing is active. */
export async function navigateAfterStartConnect(
  rpc: RpcConnectionStore,
  workspace: WorkspaceStore,
  router: Router
): Promise<void> {
  if (rpc.sessionLoaded()) {
    await router.navigateByUrl('/debug');
  } else if (workspace.hasWorkspaceCap()) {
    await router.navigateByUrl('/editor');
  }
}

export function buildStartTabCommands(deps: {
  commandChordLabel: string;
  openNewDialog: () => void;
  openWorkspacePicker: () => void;
  openImportPicker: () => void;
  openConnectPage: () => void;
  router: Router;
  cmdMode: CommandModeStore;
  searchEverywhere: SearchEverywhereStore;
  vim: VimStore;
}): LaunchCommandItem[] {
  return buildLaunchCommands({
    commandChordLabel: deps.commandChordLabel,
    createWorkspace: deps.openNewDialog,
    openWorkspace: deps.openWorkspacePicker,
    importArchive: deps.openImportPicker,
    connectRemote: deps.openConnectPage,
    openMonitor: () => void deps.router.navigateByUrl('/console'),
    openBoardComposer: () => void deps.router.navigateByUrl('/hardware'),
    openSettings: () => deps.cmdMode.settingsOpen.set(true),
    openPalette: () => deps.cmdMode.openPalette(),
    openSearchEverywhere: () => deps.searchEverywhere.openSearch(),
    openExtensions: () => deps.cmdMode.extensionsOpen.set(true),
    toggleVim: () => deps.vim.toggleEnabled(),
  });
}
