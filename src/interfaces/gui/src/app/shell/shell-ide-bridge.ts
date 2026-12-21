import type { EnvironmentInjector } from '@angular/core';
import type { Router } from '@angular/router';
import { formatHex32 } from '../shared/utils/hex';
import type { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import type { SearchCandidate, SearchEverywhereStore } from '../core/search/search-everywhere.store';
import type { BoardStore } from '../core/stores/board.store';
import type { DebugStore } from '../core/stores/debug.store';
import type { RecentElfStore } from '../core/stores/recent-elf.store';
import type { RemoteHostsStore } from '../core/stores/remote-hosts.store';
import type { WorkspaceEditorStore } from '../core/stores/workspace-editor.store';
import type { WorkspaceStore } from '../core/stores/workspace.store';
import { filterWorkspaceSearchResult, isHiddenToolPath } from '../features/editor/workspace-tree-helpers';
import type { VimStore } from '../core/vim/vim.store';
import type { CommandModeStore } from './command-mode.store';

export interface ShellBridgeDeps {
  router: Router;
  rpc: RpcConnectionStore;
  board: BoardStore;
  debug?: DebugStore;
  injector?: EnvironmentInjector;
  workspace: WorkspaceStore;
  workspaceEditor?: WorkspaceEditorStore;
  recentElf?: RecentElfStore;
  remoteHosts?: RemoteHostsStore;
  cmdMode: CommandModeStore;
  searchEverywhere: SearchEverywhereStore;
  vim: VimStore;
}

const CORE_REG_NAMES = ['pc', 'sp', 'lr', 'xpsr', 'r0', 'r1', 'r2', 'r3', 'r4', 'r5', 'r6', 'r7'] as const;

async function resolveDebugStore(deps: ShellBridgeDeps): Promise<DebugStore | null> {
  if (deps.debug) return deps.debug;
  if (!deps.injector) return null;
  const { DebugStore } = await import('../core/stores/debug.store');
  return deps.injector.get(DebugStore);
}

export function collectSymbolCandidates(deps: ShellBridgeDeps): SearchCandidate[] {
  const out: SearchCandidate[] = [];
  for (const sym of deps.board.cpu0ElfSymbols()) {
    out.push({
      id: `sym:cpu0:${sym.name}:${sym.address}`,
      category: 'symbols',
      title: sym.name,
      subtitle: `CPU0 ELF symbol · ${formatHex32(sym.address)}`,
      address: sym.address,
      onSelect: async () => {
        const debug = await resolveDebugStore(deps);
        debug?.memoryAddress.set(sym.address);
        await deps.router.navigateByUrl('/debug');
      },
    });
  }
  for (const reg of CORE_REG_NAMES) {
    const val = deps.debug?.registers()[reg];
    out.push({
      id: `sym:reg:${reg}`,
      category: 'symbols',
      title: reg.toUpperCase(),
      subtitle: val !== undefined ? `Register · ${formatHex32(val)}` : 'Core register',
      onSelect: () => void deps.router.navigateByUrl('/debug'),
    });
  }
  return out;
}

export function collectTextCandidates(deps: ShellBridgeDeps): SearchCandidate[] {
  if (!deps.debug) return [];
  const out: SearchCandidate[] = [];
  const lines = deps.debug.sourceFileLines();
  const path = deps.debug.sourceLine()?.path ?? 'source';
  for (let i = 0; i < lines.length && i < 200; i++) {
    const lineText = (lines[i] ?? '').trim();
    if (!lineText) continue;
    out.push({
      id: `text:${path}:${i + 1}`,
      category: 'text',
      title: lineText,
      subtitle: `${path}:${i + 1}`,
      path,
      line: i + 1,
      onSelect: () => void deps.router.navigateByUrl('/debug'),
    });
  }
  return out;
}

function collectWorkspaceFileCandidates(deps: ShellBridgeDeps): SearchCandidate[] {
  const editor = deps.workspaceEditor;
  if (!editor || !editor.hasAnyWorkspace()) return [];
  const out: SearchCandidate[] = [];
  for (const node of editor.treeEntries()) {
    if (node.kind === 'directory' || isHiddenToolPath(node.path)) continue;
    out.push({
      id: `ws-file:${node.path}`,
      category: 'files',
      title: node.name,
      subtitle: node.path,
      path: node.path,
      baseScore: 30,
      onSelect: async (resolved) => {
        const opened = await editor.openFile(node.path, resolved?.line);
        if (opened) await deps.router.navigateByUrl('/editor');
      },
    });
  }
  return out;
}

function createWorkspaceSearchRunner(deps: ShellBridgeDeps) {
  return {
    isAvailable: () => Boolean(deps.rpc.activeClient && deps.workspace.hasWorkspaceCap()),
    search: async ({ query, regex, caseInsensitive }: { query: string; regex: boolean; caseInsensitive: boolean }) => {
      const client = deps.rpc.activeClient;
      if (!client || !deps.workspace.hasWorkspaceCap()) return null;
      const res = await client.workspaceSearch({
        path: '',
        query,
        regex,
        caseInsensitive,
        maxResults: 100,
        maxFiles: 40,
      });
      return res ? filterWorkspaceSearchResult(res) : null;
    },
    openMatch: async (path: string, line: number) => {
      if (deps.workspaceEditor) {
        const opened = await deps.workspaceEditor.openFile(path, line);
        if (opened) await deps.router.navigateByUrl('/editor');
      } else {
        await deps.router.navigate(['/editor'], { queryParams: { file: path } });
      }
    },
  };
}

function registerShellJumpHandlers(deps: ShellBridgeDeps): void {
  deps.searchEverywhere.registerJumpHandlers({
    onAddress: async (address) => {
      const debug = await resolveDebugStore(deps);
      if (debug) {
        if (deps.rpc.isConnected() && deps.rpc.sessionLoaded()) debug.openMemoryAtAddress(address >>> 0);
        else { debug.requestedInspectorTab.set('memory'); debug.memoryAddress.set(address >>> 0); }
      }
      deps.rpc.pushToast(`Jumped to ${formatHex32(address)}`);
      await deps.router.navigateByUrl('/debug');
    },
    onLine: async (line) => {
      const active = deps.workspaceEditor?.activeTab();
      if (active && deps.router.url.startsWith('/editor')) {
        deps.workspaceEditor?.pendingJumpLine.set({ path: active.path, line });
        deps.rpc.pushToast(`Jumped to ${active.name}:${line}`);
        return;
      }
      deps.rpc.pushToast(`Jumped to line ${line}`);
      await deps.router.navigateByUrl('/debug');
    },
    onWorkspace: async (ws) => {
      deps.workspace.recordRecentWorkspace({ ...ws });
      const ok = await deps.rpc.connect(ws.wsUrl);
      if (ok) {
        deps.workspace.addSavedHost(ws.wsUrl);
        await deps.router.navigateByUrl('/debug');
      } else {
        await deps.router.navigateByUrl('/launch');
      }
    },
  });
}

/** Wires Search Everywhere providers, live workspace regex search, and quick-jump handlers. */
export function registerShellSearchProviders(deps: ShellBridgeDeps): () => void {
  const unsubs = [
    deps.searchEverywhere.registerProvider('shell-actions', () =>
      deps.cmdMode
        .resolvedCommands()
        .filter((item) => item.enabled)
        .map((item) => ({
          id: `action:${item.action.id}`,
          category: 'actions' as const,
          title: item.action.label,
          subtitle: item.action.category,
          shortcut: item.shortcutLabel || undefined,
          onSelect: () => void deps.cmdMode.execute(item),
        }))
    ),
    deps.searchEverywhere.registerProvider('shell-symbols', () => collectSymbolCandidates(deps)),
    deps.searchEverywhere.registerProvider('shell-text', () => collectTextCandidates(deps)),
    deps.searchEverywhere.registerProvider('shell-workspace-files', () => collectWorkspaceFileCandidates(deps)),
    deps.searchEverywhere.registerProvider('shell-hosts', () =>
      (deps.remoteHosts?.profiles() ?? []).map((host) => ({
        id: `host:${host.id}`,
        category: 'actions' as const,
        title: `Connect: ${host.name}`,
        subtitle: `${host.transportLabel} · ${host.endpointUrl}`,
        onSelect: async () => {
          const ok = await deps.rpc.connect(host.wsUrl, false, { profileName: host.name });
          await deps.router.navigateByUrl(ok ? '/debug' : '/connect');
        },
      }))
    ),
    deps.searchEverywhere.registerProvider('shell-recent-elfs', () =>
      (deps.recentElf?.entries() ?? []).map((entry) => ({
        id: `recent-elf:${entry.id}`,
        category: 'files' as const,
        title: entry.fileName,
        subtitle: `${entry.workspacePath ?? entry.sourceKind} · ${entry.wsUrl}`,
        onSelect: () => void deps.recentElf?.openRecent(entry),
      }))
    ),
    deps.searchEverywhere.registerWorkspaceSearchRunner(createWorkspaceSearchRunner(deps)),
    deps.searchEverywhere.registerOnOpenHook(() => {
      if (deps.workspace.hasWorkspaceCap() && deps.workspaceEditor && deps.workspaceEditor.treeEntries().length === 0) {
        void deps.workspaceEditor.refreshTree();
      }
    }),
  ];

  registerShellJumpHandlers(deps);
  if (typeof window !== 'undefined') {
    const onCaptureKeyDown = (event: KeyboardEvent): void => {
      if (deps.cmdMode.hasOpenOverlay()) {
        deps.searchEverywhere.resetDoubleShift();
        return;
      }
      deps.searchEverywhere.handleWindowKeyDown(event);
    };
    const onCaptureKeyUp = (event: KeyboardEvent): void => {
      if (deps.searchEverywhere.open() || deps.cmdMode.hasOpenOverlay()) return;
      deps.searchEverywhere.handleWindowKeyUp(event);
    };
    window.addEventListener('keydown', onCaptureKeyDown, true);
    window.addEventListener('keyup', onCaptureKeyUp, true);
    unsubs.push(
      () => window.removeEventListener('keydown', onCaptureKeyDown, true),
      () => window.removeEventListener('keyup', onCaptureKeyUp, true)
    );
  }
  return () => {
    for (const unsub of unsubs) unsub();
  };
}

/** Registers Vim `:ex` command handlers for `:ext`, `:help`, `:connect`, `:e`, `:0x...`, and `:q`. */
export function registerShellExHandlers(deps: ShellBridgeDeps): () => void {
  const unsubs = [
    deps.vim.registerExHandler('extensions', () => { deps.cmdMode.extensionsOpen.set(true); }),
    deps.vim.registerExHandler('help', () => { deps.cmdMode.helpOpen.set(true); }),
    deps.vim.registerExHandler('connect', async (cmd) => {
      if (cmd.kind !== 'connect') return false;
      const targetUrl = cmd.url.trim();
      if (!targetUrl) { await deps.router.navigateByUrl('/connect'); return true; }
      if (await deps.rpc.connect(targetUrl)) deps.workspace.addSavedHost(targetUrl);
      return true;
    }),
    deps.vim.registerExHandler('edit', async (cmd) => {
      if (cmd.kind !== 'edit') return false;
      if (cmd.file && (deps.workspaceEditor?.hasAnyWorkspace() ?? deps.workspace.hasWorkspaceCap())) {
        await deps.router.navigate(['/editor'], { queryParams: { file: cmd.file } });
      }
      else if (cmd.file) deps.searchEverywhere.openSearch('files', cmd.file);
      else await deps.router.navigateByUrl(deps.workspace.hasWorkspaceCap() ? '/editor' : '/debug');
      return true;
    }),
    deps.vim.registerExHandler('goto-address', async (cmd) => {
      if (cmd.kind !== 'goto-address') return false;
      const debug = await resolveDebugStore(deps);
      debug?.memoryAddress.set(cmd.address >>> 0);
      debug?.requestedInspectorTab.set('memory');
      await deps.router.navigateByUrl('/debug');
      if (debug && deps.rpc.isConnected()) await debug.readMemoryPage(cmd.address >>> 0);
      deps.rpc.pushToast(`Jumped to ${formatHex32(cmd.address)}`);
      return true;
    }),
    deps.vim.registerExHandler('write', async (cmd) => {
      const ed = deps.workspaceEditor;
      if (cmd.kind !== 'write' || !ed) return false;
      const tab = ed.activeTab();
      if (!tab || tab.kind !== 'text') { deps.rpc.pushToast('No open text file to save', 'neutral'); return true; }
      await ed.saveTab(tab.path, cmd.force);
      return true;
    }),
    deps.vim.registerExHandler('write-quit', async () => {
      const ed = deps.workspaceEditor;
      const tab = ed?.activeTab();
      if (!ed || !tab || tab.kind !== 'text') { deps.cmdMode.closeOverlays(); return true; }
      if (!tab.dirty || (await ed.saveTab(tab.path))) ed.closeTab(tab.path);
      return true;
    }),
    deps.vim.registerExHandler('goto-line', (cmd) => {
      const ed = deps.workspaceEditor;
      if (cmd.kind !== 'goto-line' || !ed) return false;
      const tab = ed.activeTab();
      if (tab && tab.kind === 'text' && deps.router.url.startsWith('/editor')) {
        ed.pendingJumpLine.set({ path: tab.path, line: Math.max(1, cmd.line) });
        return true;
      }
      return false;
    }),
    deps.vim.registerExHandler('quit', (cmd) => {
      if (deps.cmdMode.hasOpenOverlay() || deps.searchEverywhere.open()) {
        deps.cmdMode.closeOverlays(); deps.searchEverywhere.closeSearch();
        return true;
      }
      const ed = deps.workspaceEditor;
      const tab = ed?.activeTab();
      if (ed && tab && deps.router.url.startsWith('/editor')) {
        if (cmd.kind === 'quit' && cmd.force) ed.closeTab(tab.path);
        else ed.requestCloseTab(tab.path);
      }
      return true;
    }),
  ];

  return () => {
    for (const unsub of unsubs) unsub();
  };
}
