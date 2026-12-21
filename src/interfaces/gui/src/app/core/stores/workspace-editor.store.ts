import { Injectable, computed, inject, signal } from '@angular/core';
import {
  WORKSPACE_MAX_FILE_BYTES, WorkspaceCreateKind, WorkspaceEntryKind,
  type WorkspaceSearchResult, type WorkspaceTreeNode,
} from 'ra8-rpc-client';
import { type EditorElfSummary, type EditorTab, loadEditorTabFromClient } from '../../features/editor/workspace-editor-io';
import { formatWorkspaceRpcError, validateWorkspaceRelativePath } from '../../features/editor/workspace-file-routing';
import {
  ancestorsOf, filterWorkspaceSearchResult, pathMatchesOrDescends, pruneExpandedDirsOnDelete,
  rewriteExpandedDirsOnMove, rewriteMovedPath, rewriteTabOnMove,
} from '../../features/editor/workspace-tree-helpers';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { WorkbenchLayoutStore } from '../../workbench/workbench-layout.store';
import { LocalWorkspaceService } from './local-workspace.service';
import { WorkspaceStore } from './workspace.store';

export type { EditorElfSummary, EditorTab };

@Injectable({ providedIn: 'root' })
export class WorkspaceEditorStore {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly workspace = inject(WorkspaceStore);
  private readonly layout = inject(WorkbenchLayoutStore);
  public readonly local = inject(LocalWorkspaceService);
  public readonly activeSource = computed<'remote' | 'scratch' | 'folder' | 'none'>(() =>
    this.local.active() ? this.local.mode() : (this.workspace.hasWorkspaceCap() ? 'remote' : 'none')
  );
  public readonly hasAnyWorkspace = computed<boolean>(() => this.activeSource() !== 'none');

  public readonly treeEntries = signal<WorkspaceTreeNode[]>([]);
  public readonly treeLoading = signal<boolean>(false);
  public readonly treeTruncated = signal<boolean>(false);
  public readonly expandedDirs = signal<Set<string>>(new Set());
  public readonly tabs = signal<EditorTab[]>([]);
  public readonly activeTabPath = signal<string | null>(null);
  public readonly openingPath = signal<string | null>(null);
  public readonly fileError = signal<string | null>(null);
  public readonly searchQuery = signal<string>('');
  public readonly searchRegex = signal<boolean>(false);
  public readonly searchCaseInsensitive = signal<boolean>(true);
  public readonly searchLoading = signal<boolean>(false);
  public readonly searchResult = signal<WorkspaceSearchResult | null>(null);
  public readonly searchError = signal<string | null>(null);
  public readonly pendingJumpLine = signal<{ path: string; line: number } | null>(null);
  public readonly pendingClosePath = signal<string | null>(null);

  public readonly activeTab = computed<EditorTab | null>(() => this.tabs().find((t) => t.path === this.activeTabPath()) ?? null);
  public readonly hasDirtyTabs = computed<boolean>(() => this.tabs().some((tab) => tab.dirty));
  constructor() { this.rpc.disconnected$.subscribe(() => this.handleDisconnect()); }

  public handleDisconnect(): void {
    if (this.local.active()) return;
    const dirty = this.tabs().filter((t) => t.dirty);
    if (dirty.length === 0) { this.resetState(); return; }
    this.treeEntries.set([]); this.treeTruncated.set(false); this.searchResult.set(null); this.pendingClosePath.set(null);
    this.tabs.set(dirty);
    if (!dirty.some((t) => t.path === this.activeTabPath())) this.activeTabPath.set(dirty[0]?.path ?? null);
    this.fileError.set('Disconnected — unsaved changes preserved locally. Reconnect to save.');
  }
  public resetState(): void {
    this.local.clear(); this.treeEntries.set([]); this.treeTruncated.set(false); this.expandedDirs.set(new Set());
    this.tabs.set([]); this.activeTabPath.set(null); this.fileError.set(null);
    this.searchResult.set(null); this.searchError.set(null); this.pendingJumpLine.set(null); this.pendingClosePath.set(null);
  }
  public async openScratchWorkspace(): Promise<void> {
    if (!this.confirmDiscardDirty()) return;
    const entries = this.local.openScratch(); this.treeEntries.set(entries); this.treeTruncated.set(false);
    this.expandedDirs.set(new Set(['src'])); this.fileError.set(null); this.tabs.set([]);
    this.layout.sidebarOpen.set(true);
    await this.openFile('src/main.zig');
  }
  public async openLocalFolderWorkspace(): Promise<boolean> {
    if (!this.confirmDiscardDirty()) return false;
    try {
      const entries = await this.local.openLocalFolder(); if (!entries) return false;
      this.treeEntries.set(entries); this.treeTruncated.set(this.local.lastWalkTruncated()); this.expandedDirs.set(new Set());
      this.tabs.set([]); this.activeTabPath.set(null); this.fileError.set(null);
      this.layout.sidebarOpen.set(true); return true;
    } catch (err) { if ((err as Error)?.name !== 'AbortError') this.fileError.set(String(err)); return false; }
  }
  private confirmDiscardDirty(): boolean {
    if (!this.hasDirtyTabs() || typeof window === 'undefined' || typeof window.confirm !== 'function') return true;
    return window.confirm('Discard unsaved open tabs and switch workspace?');
  }
  public async refreshTree(): Promise<WorkspaceTreeNode[]> {
    if (this.local.active()) return this.treeEntries();
    const client = this.rpc.activeClient;
    if (!client || !this.workspace.hasWorkspaceCap()) { this.treeEntries.set([]); return []; }
    this.treeLoading.set(true);
    try {
      const page = await client.workspaceTree({ maxDepth: 8, maxEntries: 500, skipIgnored: true });
      this.treeEntries.set(page.entries); this.treeTruncated.set(page.truncated);
      if (this.expandedDirs().size === 0) this.expandedDirs.set(new Set(page.entries.filter((e) => e.kind === 'directory' && !e.path.includes('/')).map((e) => e.path)));
      return page.entries;
    } catch (err) { this.fileError.set(formatWorkspaceRpcError(err, '.')); return []; }
    finally { this.treeLoading.set(false); }
  }

  public toggleDir(dirPath: string): void { this.expandedDirs.update((prev) => { const n = new Set(prev); n.has(dirPath) ? n.delete(dirPath) : n.add(dirPath); return n; }); }
  public expandDir(dirPath: string): void { if (dirPath) this.expandedDirs.update((prev) => new Set([...prev, ...ancestorsOf(dirPath), dirPath])); }
  public collapseDir(dirPath: string): void { this.expandedDirs.update((prev) => { const n = new Set(prev); n.delete(dirPath); return n; }); }
  public collapseAllDirs(): void { this.expandedDirs.set(new Set()); }
  public selectTab(path: string): void { if (this.tabs().some((t) => t.path === path)) { this.activeTabPath.set(path); this.fileError.set(null); } }
  public requestCloseTab(path: string): void {
    const tab = this.tabs().find((t) => t.path === path);
    if (!tab) return;
    if (tab.dirty) this.pendingClosePath.set(path); else this.closeTab(path);
  }
  public closeTab(path: string): void {
    if (this.pendingClosePath() === path) this.pendingClosePath.set(null);
    const list = this.tabs(); const idx = list.findIndex((t) => t.path === path); if (idx < 0) return;
    const next = list.filter((t) => t.path !== path); this.tabs.set(next);
    if (this.activeTabPath() === path) this.activeTabPath.set(next[Math.min(idx, next.length - 1)]?.path ?? null);
  }

  public async openFile(rawPath: string, line?: number): Promise<EditorTab | null> {
    const cleanPath = this.validateOrFail(rawPath);
    if (!cleanPath) return null;
    const existing = this.tabs().find((tab) => tab.path === cleanPath);
    if (existing) {
      this.activeTabPath.set(cleanPath);
      if (line && line > 0) this.pendingJumpLine.set({ path: cleanPath, line });
      return existing;
    }
    if (this.activeSource() === 'scratch' || this.activeSource() === 'folder') {
      const tab = await this.local.readTab(cleanPath);
      if (!tab) { this.fileError.set(`File not found: ${cleanPath}`); return null; }
      this.tabs.update((prev) => [...prev.filter((t) => t.path !== cleanPath), tab]);
      this.activeTabPath.set(cleanPath); if (line && line > 0) this.pendingJumpLine.set({ path: cleanPath, line });
      return tab;
    }
    const client = this.rpc.activeClient;
    if (!client || !this.workspace.hasWorkspaceCap()) {
      this.fileError.set('Connect to a workspace-enabled backend before opening files.');
      return null;
    }
    this.openingPath.set(cleanPath);
    try {
      const meta = await client.workspaceMeta(cleanPath);
      if (meta.kind === WorkspaceEntryKind.Directory) {
        this.expandDir(cleanPath);
        return null;
      }
      const tab = await loadEditorTabFromClient(client, cleanPath, meta);
      this.tabs.update((prev) => [...prev.filter((t) => t.path !== cleanPath), tab]);
      this.activeTabPath.set(cleanPath);
      if (line && line > 0) this.pendingJumpLine.set({ path: cleanPath, line });
      return tab;
    } catch (err) {
      this.fileError.set(formatWorkspaceRpcError(err, cleanPath));
      return null;
    } finally {
      this.openingPath.set(null);
    }
  }

  public updateActiveContent(nextContent: string): void {
    const active = this.activeTabPath(); if (!active) return;
    this.tabs.update((l) => l.map((t) => t.path === active && t.kind === 'text' ? { ...t, content: nextContent, dirty: nextContent !== t.savedContent, saveError: null } : t));
  }
  public revertActiveTab(): void {
    const active = this.activeTabPath(); if (!active) return;
    this.tabs.update((l) => l.map((t) => t.path === active && t.kind === 'text' ? { ...t, content: t.savedContent, dirty: false, saveError: null } : t));
  }

  public async reloadTab(path = this.activeTabPath()): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !path) return false;
    try {
      const fresh = await loadEditorTabFromClient(client, path, await client.workspaceMeta(path));
      this.tabs.update((list) => list.map((t) => (t.path === path ? fresh : t)));
      this.rpc.pushToast(`Reloaded ${path} from disk`);
      return true;
    } catch (err) { this.patchTab(path, { saveError: formatWorkspaceRpcError(err, path) }); return false; }
  }

  public async saveTab(path = this.activeTabPath(), force = false): Promise<boolean> {
    const tab = this.tabs().find((t) => t.path === path);
    if (!tab || tab.kind !== 'text' || tab.saving) return false;
    if (this.activeSource() === 'scratch' || this.activeSource() === 'folder') {
      const ok = await this.local.saveFile(tab.path, tab.content);
      if (ok) {
        const sizeBytes = new TextEncoder().encode(tab.content).length;
        this.patchTab(tab.path, { dirty: false, savedContent: tab.content, sizeBytes, saveError: null, lastSavedIso: new Date().toISOString() });
        this.rpc.pushToast(this.local.mode() === 'scratch' ? `Saved ${tab.path} (in-browser)` : `Saved ${tab.path}`);
      }
      return ok;
    }
    if (this.rpc.observeOnly()) { this.rpc.pushToast('Observe-only mode: cannot save files.', 'fault'); return false; }
    const client = this.rpc.activeClient;
    if (!client) return false;
    const bytes = new TextEncoder().encode(tab.content);
    if (bytes.length > WORKSPACE_MAX_FILE_BYTES) {
      this.patchTab(tab.path, { saveError: `File exceeds ${WORKSPACE_MAX_FILE_BYTES} byte limit.` });
      return false;
    }
    this.patchTab(tab.path, { saving: true, saveError: null });
    try {
      const expected = force ? (await client.workspaceReadText({ path: tab.path, offset: 0n, length: 1, rejectBinary: false })).version : tab.version;
      const nextVersion = await client.workspaceWrite({ path: tab.path, expected, bytes });
      this.patchTab(tab.path, { saving: false, dirty: false, savedContent: tab.content, sizeBytes: bytes.length, version: nextVersion, saveError: null, lastSavedIso: new Date().toISOString() });
      this.rpc.pushToast(`Saved ${tab.path}`);
      return true;
    } catch (err) {
      this.patchTab(tab.path, { saving: false, saveError: formatWorkspaceRpcError(err, tab.path, 'save') });
      return false;
    }
  }

  public async createFile(rawPath: string): Promise<EditorTab | null> {
    const path = this.validateOrFail(rawPath);
    if (!path) return null;
    if (this.activeSource() === 'scratch') {
      this.treeEntries.set(this.local.createFile(path)); this.expandDir(ancestorsOf(path).at(-1) ?? '');
      return this.openFile(path);
    }
    const client = this.requireWorkspaceClient();
    if (!client) return null;
    try {
      await client.workspaceCreateEntry({ path, kind: WorkspaceCreateKind.File, mkdirP: true });
      this.expandDir(ancestorsOf(path).at(-1) ?? '');
      await this.refreshTree();
      this.rpc.pushToast(`Created ${path}`);
      return await this.openFile(path);
    } catch (err) {
      this.fileError.set(formatWorkspaceRpcError(err, path, 'create'));
      return null;
    }
  }

  public async createFolder(rawPath: string): Promise<string | null> {
    const path = this.validateOrFail(rawPath);
    const client = path ? this.requireWorkspaceClient() : null;
    if (!path || !client) return null;
    try {
      await client.workspaceCreateEntry({ path, kind: WorkspaceCreateKind.Directory, mkdirP: true });
      this.expandDir(path);
      await this.refreshTree();
      this.rpc.pushToast(`Created folder ${path}`);
      return path;
    } catch (err) {
      this.fileError.set(formatWorkspaceRpcError(err, path, 'create'));
      return null;
    }
  }

  public async moveEntry(rawFrom: string, rawTo: string, overwrite = false): Promise<string | null> {
    const fromPath = this.validateOrFail(rawFrom);
    const toPath = fromPath ? this.validateOrFail(rawTo) : null;
    if (!fromPath || !toPath) return null;
    if (fromPath === toPath) return toPath;
    if (this.activeSource() === 'scratch') {
      this.treeEntries.set(this.local.moveFile(fromPath, toPath));
      this.applyMoveToState(fromPath, toPath); return toPath;
    }
    const client = this.requireWorkspaceClient();
    if (!client) return null;
    try {
      await client.workspaceMoveEntry({ from: fromPath, to: toPath, overwrite });
      this.applyMoveToState(fromPath, toPath); await this.refreshTree();
      this.rpc.pushToast(`Moved ${fromPath} to ${toPath}`);
      return toPath;
    } catch (err) { this.fileError.set(formatWorkspaceRpcError(err, toPath, 'move')); return null; }
  }

  public async deleteEntry(rawPath: string, recursive = true): Promise<boolean> {
    const path = this.validateOrFail(rawPath);
    if (!path) return false;
    if (this.activeSource() === 'scratch') {
      this.treeEntries.set(this.local.deleteFile(path));
      this.applyDeleteToState(path); return true;
    }
    const client = this.requireWorkspaceClient();
    if (!client) return false;
    try {
      if (!(await client.workspaceDeleteEntry({ path, recursive }))) return false;
      this.applyDeleteToState(path); await this.refreshTree();
      this.rpc.pushToast(`Deleted ${path}`);
      return true;
    } catch (err) { this.fileError.set(formatWorkspaceRpcError(err, path)); return false; }
  }

  public async runSearch(query = this.searchQuery()): Promise<WorkspaceSearchResult | null> {
    this.searchQuery.set(query);
    const trimmed = query.trim();
    if (!trimmed) { this.searchResult.set(null); this.searchError.set(null); return null; }
    if (this.activeSource() === 'scratch') {
      try {
        const res = this.local.searchFiles(trimmed, { regex: this.searchRegex(), caseInsensitive: this.searchCaseInsensitive() });
        this.searchResult.set(res); this.searchError.set(null); return res;
      } catch (err) { this.searchError.set(String(err)); this.searchResult.set(null); return null; }
    }
    if (this.activeSource() === 'folder') { this.searchError.set('Workspace search requires a Scratch or daemon-backed workspace.'); this.searchResult.set(null); return null; }
    const client = this.rpc.activeClient;
    if (!client || !this.workspace.hasWorkspaceCap()) return null;
    this.searchLoading.set(true); this.searchError.set(null);
    try {
      const res = await client.workspaceSearch({ path: '', query: trimmed, regex: this.searchRegex(), caseInsensitive: this.searchCaseInsensitive(), maxResults: 100, maxFiles: 50 });
      const filtered = filterWorkspaceSearchResult(res); this.searchResult.set(filtered); return filtered;
    } catch (err) { this.searchError.set(formatWorkspaceRpcError(err, trimmed)); this.searchResult.set(null); return null; }
    finally { this.searchLoading.set(false); }
  }

  private applyMoveToState(fromPath: string, toPath: string): void {
    this.tabs.update((list) => list.map((tab) => rewriteTabOnMove(tab, fromPath, toPath)));
    const active = this.activeTabPath();
    if (active && pathMatchesOrDescends(active, fromPath)) this.activeTabPath.set(rewriteMovedPath(active, fromPath, toPath));
    const pending = this.pendingClosePath();
    if (pending && pathMatchesOrDescends(pending, fromPath)) this.pendingClosePath.set(rewriteMovedPath(pending, fromPath, toPath));
    this.expandedDirs.update((dirs) => rewriteExpandedDirsOnMove(dirs, fromPath, toPath));
  }

  private applyDeleteToState(path: string): void {
    const remaining = this.tabs().filter((tab) => !pathMatchesOrDescends(tab.path, path));
    this.tabs.set(remaining);
    const active = this.activeTabPath();
    if (active && pathMatchesOrDescends(active, path)) this.activeTabPath.set(remaining[0]?.path ?? null);
    const pending = this.pendingClosePath();
    if (pending && pathMatchesOrDescends(pending, path)) this.pendingClosePath.set(null);
    this.expandedDirs.update((dirs) => pruneExpandedDirsOnDelete(dirs, path));
  }

  private validateOrFail(rawPath: string): string | null {
    const validated = validateWorkspaceRelativePath(rawPath);
    if (!validated.ok) { this.fileError.set(validated.error); return null; }
    this.fileError.set(null);
    return validated.path;
  }

  private requireWorkspaceClient() {
    if (this.rpc.observeOnly()) { this.fileError.set('Observe-only mode: workspace edits disabled.'); return null; }
    const client = this.rpc.activeClient;
    if (!client || !this.workspace.hasWorkspaceCap()) { this.fileError.set('No workspace attached.'); return null; }
    return client;
  }

  private patchTab(path: string, patch: Partial<EditorTab>): void {
    this.tabs.update((list) => list.map((tab) => (tab.path === path ? { ...tab, ...patch } : tab)));
  }
}
