import { Injectable, computed, inject, signal } from '@angular/core';
import {
  type BuildStartArgs,
  type BuildStatus,
  CAP_BUILD,
  CAP_PROJECT,
  CAP_TARGETS,
  CAP_WORKSPACE,
  ErrorCode,
  type ProjectPrepared,
  RA8RpcClient,
  RpcCallError,
  type TargetEntry,
  type TargetPerformArgs,
  type TargetSelection,
  type WorkspaceContents,
  type WorkspaceCreateArgs,
  type WorkspaceInfo,
  type WorkspaceOpenArgs,
  type WorkspacePage,
  type WorkspaceRegistryRecord,
  type WorkspaceVersion,
  type WorkspaceWriteArgs,
} from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import {
  RECENT_WORKSPACES_KEY,
  type RecentWorkspaceEntry,
  SAVED_HOSTS_KEY,
  defaultSavedHosts,
  loadWorkspaceStorage,
  saveWorkspaceStorage,
} from './workspace-storage';

export type { RecentWorkspaceEntry };

function isOptionalWorkspaceUnavailable(err: unknown): boolean {
  return (
    err instanceof RpcCallError &&
    (err.code === ErrorCode.WorkspaceUnavailable || err.code === ErrorCode.UnknownMethod)
  );
}

@Injectable({ providedIn: 'root' })
export class WorkspaceStore {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly onStorageError = (msg: string): void => this.rpc.errorMessage.set(msg);

  public readonly recentWorkspaces = signal<RecentWorkspaceEntry[]>(
    loadWorkspaceStorage<RecentWorkspaceEntry[]>(RECENT_WORKSPACES_KEY, [], this.onStorageError)
  );
  public readonly savedHosts = signal<string[]>(
    loadWorkspaceStorage<string[]>(SAVED_HOSTS_KEY, defaultSavedHosts(), this.onStorageError)
      .filter((u) => /^wss?:\/\//i.test(u.trim()))
  );
  public readonly activeWorkspace = signal<WorkspaceInfo | null>(null);
  public readonly registryWorkspaces = signal<WorkspaceRegistryRecord[]>([]);
  public readonly registryActiveId = signal<string>('');
  public readonly workspacePage = signal<WorkspacePage | null>(null);
  public readonly workspaceWatchIds = signal<number[]>([]);
  public readonly activeBuildId = signal<bigint | null>(null);
  public readonly buildStatus = signal<BuildStatus | null>(null);
  public readonly buildRunning = signal<boolean>(false);
  public readonly buildLog = signal<string[]>([]);
  public readonly activeProjectConfig = signal<string>('');
  public readonly projectReceipt = signal<string | null>(null);
  public readonly targets = signal<TargetEntry[]>([]);
  public readonly reservedTarget = signal<TargetSelection | null>(null);
  public readonly lastTargetOutput = signal<string>('');

  public readonly hasWorkspaceCap = computed(
    () => this.rpc.hasCapability(CAP_WORKSPACE) || Boolean(this.activeWorkspace()?.attached)
  );
  public readonly hasBuildCap = computed(() => this.rpc.hasCapability(CAP_BUILD));
  public readonly hasProjectCap = computed(() => this.rpc.hasCapability(CAP_PROJECT));
  public readonly hasTargetsCap = computed(() => this.rpc.hasCapability(CAP_TARGETS));

  constructor() {
    this.rpc.connected$.subscribe(() => void this.refreshWorkspaceState());
    this.rpc.disconnected$.subscribe(() => {
      this.activeWorkspace.set(null);
      this.registryWorkspaces.set([]);
      this.registryActiveId.set('');
      this.workspacePage.set(null);
      this.workspaceWatchIds.set([]);
      this.buildRunning.set(false);
      this.activeBuildId.set(null);
      this.reservedTarget.set(null);
    });
  }

  public recordRecentWorkspace(entry: Omit<RecentWorkspaceEntry, 'lastOpenedIso'>): void {
    const nextEntry: RecentWorkspaceEntry = { ...entry, lastOpenedIso: new Date().toISOString() };
    this.recentWorkspaces.update((prev) => {
      const merged = [nextEntry, ...prev.filter((w) => w.id !== entry.id)].slice(0, 20);
      merged.sort((a, b) => Number(b.pinned) - Number(a.pinned));
      saveWorkspaceStorage(RECENT_WORKSPACES_KEY, merged, this.onStorageError);
      return merged;
    });
    this.addSavedHost(entry.wsUrl);
  }

  public togglePinWorkspace(id: string): void {
    this.recentWorkspaces.update((prev) => {
      const updated = prev
        .map((item) => (item.id === id ? { ...item, pinned: !item.pinned } : item))
        .sort((a, b) => Number(b.pinned) - Number(a.pinned));
      saveWorkspaceStorage(RECENT_WORKSPACES_KEY, updated, this.onStorageError);
      return updated;
    });
  }

  public removeWorkspace(id: string): void {
    this.recentWorkspaces.update((prev) => {
      const next = prev.filter((item) => item.id !== id);
      saveWorkspaceStorage(RECENT_WORKSPACES_KEY, next, this.onStorageError);
      return next;
    });
  }

  public addSavedHost(wsUrl: string): void {
    const clean = wsUrl.trim();
    if (!clean || !/^wss?:\/\//i.test(clean)) return;
    this.savedHosts.update((prev) => {
      const next = [clean, ...prev.filter((u) => u !== clean)].slice(0, 12);
      saveWorkspaceStorage(SAVED_HOSTS_KEY, next, this.onStorageError);
      return next;
    });
  }

  public async refreshWorkspaceState(): Promise<void> {
    await this.refreshWorkspaceInfo(true);
    await this.listRegistryWorkspaces(true);
  }

  public async refreshWorkspaceInfo(silent = true): Promise<WorkspaceInfo | null> {
    return this.callRegistry(silent, 'Workspace info failed', null, async (client) => {
      const info = await client.workspaceInfo();
      this.applyWorkspaceInfo(info);
      return info;
    });
  }

  public async listRegistryWorkspaces(silent = true): Promise<WorkspaceRegistryRecord[]> {
    return this.callRegistry(silent, 'Workspace registry list failed', [], async (client) => {
      const page = await client.workspaceListWorkspaces();
      this.registryWorkspaces.set(page.entries);
      this.registryActiveId.set(page.activeId);
      return page.entries;
    });
  }

  public async createWorkspace(args: WorkspaceCreateArgs): Promise<WorkspaceInfo | null> {
    return this.callRegistry(false, 'Create workspace failed', null, async (client) => {
      const info = await client.workspaceCreate(args);
      this.applyWorkspaceInfo(info);
      await this.listRegistryWorkspaces(true);
      return info;
    });
  }

  public async openWorkspace(args: WorkspaceOpenArgs): Promise<WorkspaceInfo | null> {
    return this.callRegistry(false, 'Open workspace failed', null, async (client) => {
      const info = await client.workspaceOpen(args);
      this.applyWorkspaceInfo(info);
      await this.listRegistryWorkspaces(true);
      return info;
    });
  }

  public async detachWorkspace(): Promise<boolean> {
    return this.callRegistry(false, 'Detach workspace failed', false, async (client) => {
      const ok = await client.workspaceDetach();
      if (ok) {
        this.activeWorkspace.set(null);
        this.registryActiveId.set('');
        this.workspacePage.set(null);
      }
      return ok;
    });
  }

  public async removeRegistryWorkspace(id: string): Promise<boolean> {
    return this.callRegistry(false, 'Remove workspace failed', false, async (client) => {
      const ok = await client.workspaceRemove(id);
      if (ok) {
        if (this.activeWorkspace()?.id === id) this.activeWorkspace.set(null);
        await this.listRegistryWorkspaces(true);
      }
      return ok;
    });
  }

  public async listWorkspace(path: string, offset = 0, limit = 64): Promise<WorkspacePage | null> {
    const clampedLimit = Math.min(Math.max(1, limit), 64);
    return this.callCap(CAP_WORKSPACE, 'Workspace list failed', null, async (c) => {
      const page = await c.workspaceList({ path, offset, limit: clampedLimit });
      this.workspacePage.set(page);
      return page;
    });
  }

  public statWorkspace(path: string): Promise<WorkspaceVersion | null> {
    return this.callCap(CAP_WORKSPACE, 'Workspace stat failed', null, (c) => c.workspaceStat(path));
  }
  public readWorkspaceFile(path: string, offset = 0n, length?: number): Promise<WorkspaceContents | null> {
    return this.callCap(CAP_WORKSPACE, 'Workspace read failed', null, (c) => c.workspaceRead({ path, offset, length }));
  }
  public writeWorkspaceFile(args: WorkspaceWriteArgs): Promise<WorkspaceVersion | null> {
    return this.callCap(CAP_WORKSPACE, 'Workspace write failed', null, (c) => c.workspaceWrite(args));
  }
  public async watchWorkspace(path: string): Promise<number | null> {
    return this.callCap(CAP_WORKSPACE, 'Workspace watch failed', null, async (c) => {
      const id = await c.workspaceWatch(path);
      this.workspaceWatchIds.update((ids) => [...ids.filter((x) => x !== id), id]);
      return id;
    });
  }
  public async unwatchWorkspace(id: number): Promise<boolean> {
    return this.callCap(CAP_WORKSPACE, 'Workspace unwatch failed', false, async (c) => {
      const ok = await c.workspaceUnwatch(id);
      if (ok) this.workspaceWatchIds.update((ids) => ids.filter((x) => x !== id));
      return ok;
    });
  }
  public async startBuild(args: BuildStartArgs): Promise<bigint | null> {
    return this.callCap(CAP_BUILD, 'Build start failed', null, async (c) => {
      const id = await c.buildStart(args);
      this.activeBuildId.set(id);
      this.buildRunning.set(true);
      this.buildLog.set([`Started build #${id.toString()} (${args.step})`]);
      return id;
    });
  }
  public async pollBuildStatus(id = this.activeBuildId()): Promise<BuildStatus | null> {
    if (id === null) return null;
    return this.callCap(CAP_BUILD, 'Build status failed', null, async (c) => {
      const status = await c.buildStatus(id);
      this.buildStatus.set(status);
      if (status.done) this.buildRunning.set(false);
      return status;
    });
  }
  public async cancelBuild(id = this.activeBuildId()): Promise<boolean> {
    if (id === null) return false;
    return this.callCap(CAP_BUILD, 'Build cancel failed', false, async (c) => {
      const ok = await c.buildCancel(id);
      if (ok) this.buildRunning.set(false);
      return ok;
    });
  }
  public async openProject(config: string): Promise<boolean> {
    return this.callCap(CAP_PROJECT, 'Open project failed', false, async (c) => {
      const ok = await c.projectOpen(config);
      if (ok) this.activeProjectConfig.set(config);
      return ok;
    });
  }
  public async closeProject(): Promise<boolean> {
    return this.callCap(CAP_PROJECT, 'Close project failed', false, async (c) => {
      const ok = await c.projectClose();
      if (ok) {
        this.activeProjectConfig.set('');
        this.projectReceipt.set(null);
      }
      return ok;
    });
  }
  public async buildProject(recipe: string): Promise<bigint | null> {
    return this.callCap(CAP_PROJECT, 'Project build failed', null, async (c) => {
      const id = await c.projectBuild(recipe);
      this.activeBuildId.set(id);
      this.buildRunning.set(true);
      return id;
    });
  }
  public async prepareProject(id: bigint | number): Promise<ProjectPrepared | null> {
    return this.callCap(CAP_PROJECT, 'Prepare project failed', null, async (c) => {
      const prepared = await c.projectPrepare(id);
      this.projectReceipt.set(prepared.receipt);
      return prepared;
    });
  }
  public async refreshTargets(): Promise<TargetEntry[]> {
    return this.callCap(CAP_TARGETS, 'List targets failed', [], async (c) => {
      const res = await c.targetsList();
      this.targets.set(res.targets);
      return res.targets;
    });
  }
  public async reserveTarget(selection: TargetSelection): Promise<boolean> {
    return this.callCap(CAP_TARGETS, 'Reserve target failed', false, async (c) => {
      const ok = await c.targetsReserve(selection);
      if (ok) this.reservedTarget.set(selection);
      return ok;
    });
  }
  public async releaseTarget(): Promise<boolean> {
    return this.callCap(CAP_TARGETS, 'Release target failed', false, async (c) => {
      const ok = await c.targetsRelease();
      if (ok) this.reservedTarget.set(null);
      return ok;
    });
  }
  public async performTarget(args: TargetPerformArgs): Promise<string | null> {
    return this.callCap(CAP_TARGETS, 'Target action failed', null, async (c) => {
      const output = await c.targetsPerform(args);
      this.lastTargetOutput.set(output);
      return output;
    });
  }

  private applyWorkspaceInfo(info: WorkspaceInfo): void {
    this.activeWorkspace.set(info.attached ? info : null);
    if (info.attached && info.id) this.registryActiveId.set(info.id);
  }

  private async callRegistry<T>(
    silent: boolean,
    label: string,
    fallback: T,
    fn: (c: RA8RpcClient) => Promise<T>
  ): Promise<T> {
    const client = this.rpc.activeClient;
    if (!client) return fallback;
    try {
      return await fn(client);
    } catch (err) {
      if (silent && isOptionalWorkspaceUnavailable(err)) return fallback;
      if (!silent) this.rpc.reportError(label, err);
      return fallback;
    }
  }

  private async callCap<T>(cap: number, label: string, fallback: T, fn: (c: RA8RpcClient) => Promise<T>): Promise<T> {
    const client = this.rpc.activeClient;
    const allowed = cap === CAP_WORKSPACE ? this.hasWorkspaceCap() : this.rpc.hasCapability(cap);
    if (!client || !allowed) return fallback;
    try {
      return await fn(client);
    } catch (err) {
      this.rpc.reportError(label, err);
      return fallback;
    }
  }
}
