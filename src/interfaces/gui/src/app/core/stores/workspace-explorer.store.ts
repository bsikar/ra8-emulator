import { DestroyRef, Injectable, computed, inject, signal } from '@angular/core';
import { takeUntilDestroyed } from '@angular/core/rxjs-interop';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { WorkbenchLayoutStore } from '../../workbench/workbench-layout.store';
import { WorkspaceStore } from './workspace.store';

export type ExplorerVisibilityPreference = 'auto' | 'open' | 'collapsed';
export type ExplorerDialogKind = 'new-file' | 'new-folder' | 'rename' | 'move' | 'delete';

export interface ExplorerDialogRequest {
  kind: ExplorerDialogKind;
  targetPath: string;
  targetKind: 'file' | 'directory' | 'root';
}

const WIDTH_STORAGE_KEY = 'ra8.explorer.width.v1';
const DEFAULT_WIDTH_PX = 252;
const MIN_WIDTH_PX = 200;
const MAX_WIDTH_PX = 420;
const WORKBENCH_PREFIXES = ['/editor', '/debug', '/hardware', '/rewind', '/profile', '/console'] as const;

function clampWidth(px: number): number {
  if (!Number.isFinite(px)) return DEFAULT_WIDTH_PX;
  return Math.min(MAX_WIDTH_PX, Math.max(MIN_WIDTH_PX, Math.round(px)));
}

function loadSavedWidth(): number {
  if (typeof localStorage === 'undefined') return DEFAULT_WIDTH_PX;
  try {
    const raw = localStorage.getItem(WIDTH_STORAGE_KEY);
    if (!raw) return DEFAULT_WIDTH_PX;
    return clampWidth(Number.parseFloat(raw));
  } catch (err) {
    void err;
    return DEFAULT_WIDTH_PX;
  }
}

function saveWidth(px: number): void {
  if (typeof localStorage === 'undefined') return;
  try {
    localStorage.setItem(WIDTH_STORAGE_KEY, String(clampWidth(px)));
  } catch (err) {
    void err;
  }
}

function normalizeRoutePath(url: string): string {
  const clean = (url || '/launch').split('?')[0]?.split('#')[0] ?? '/launch';
  return clean || '/launch';
}

@Injectable({ providedIn: 'root' })
export class WorkspaceExplorerStore {
  private readonly workspace = inject(WorkspaceStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly layout = inject(WorkbenchLayoutStore);
  private readonly destroyRef = inject(DestroyRef);

  constructor() {
    this.rpc.disconnected$.pipe(takeUntilDestroyed(this.destroyRef)).subscribe(() => {
      this.focusedPath.set(null);
    });
  }

  public readonly shellMounted = signal<boolean>(false);
  public readonly userPreference = signal<ExplorerVisibilityPreference>('auto');
  public readonly activeRoutePath = signal<string>('/launch');
  public readonly focusedPath = signal<string | null>(null);
  public readonly panelWidthPx = signal<number>(loadSavedWidth());
  public readonly dialogRequest = signal<ExplorerDialogRequest | null>(null);

  public readonly isWorkbenchRoute = computed<boolean>(() => {
    const path = this.activeRoutePath();
    return WORKBENCH_PREFIXES.some((prefix) => path === prefix || path.startsWith(`${prefix}/`));
  });

  public readonly visible = computed<boolean>(() => {
    const pref = this.userPreference();
    if (pref === 'open') return true;
    if (pref === 'collapsed') return false;
    const path = this.activeRoutePath();
    if (path === '/editor' || path.startsWith('/editor/')) return true;
    return this.isWorkbenchRoute() && this.workspace.hasWorkspaceCap();
  });

  public setRoutePath(url: string): void {
    this.activeRoutePath.set(normalizeRoutePath(url));
  }

  public toggle(): void {
    this.userPreference.set(this.visible() ? 'collapsed' : 'open');
  }

  public open(): void {
    this.userPreference.set('open');
  }

  public collapse(): void {
    this.userPreference.set('collapsed');
  }

  public resetAuto(): void {
    this.userPreference.set('auto');
  }

  public setPanelWidth(px: number): void {
    const clamped = clampWidth(px);
    this.panelWidthPx.set(clamped);
    saveWidth(clamped);
  }

  public requestDialog(request: ExplorerDialogRequest): void {
    if (!this.visible()) this.userPreference.set('open');
    this.layout.sidebarOpen.set(true);
    this.dialogRequest.set(request);
  }

  public clearDialogRequest(): void {
    this.dialogRequest.set(null);
  }
}
