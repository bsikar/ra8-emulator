import { Injectable, effect, signal, type WritableSignal } from '@angular/core';

export type ActivityId = 'explorer' | 'debug' | 'hardware' | 'rewind' | 'profile' | 'targets';
export type DrawerTab = 'console' | 'build' | 'problems' | 'terminal' | 'rewind' | 'logic';

export const WORKBENCH_LAYOUT_STORAGE_KEY = 'ra8.workbench.layout.v1';
export const DEFAULT_DRAWER_HEIGHT_PX = 240;
export const MIN_DRAWER_HEIGHT_PX = 120;
export const MAX_DRAWER_HEIGHT_PX = 900;

const VALID_ACTIVITIES: readonly ActivityId[] = [
  'explorer',
  'debug',
  'hardware',
  'rewind',
  'profile',
  'targets',
];

const VALID_DRAWER_TABS: readonly DrawerTab[] = [
  'console',
  'build',
  'problems',
  'terminal',
  'rewind',
  'logic',
];

interface PersistedLayout {
  activeActivity: ActivityId;
  sidebarOpen: boolean;
  bottomDrawerOpen: boolean;
  bottomDrawerTab: DrawerTab;
  bottomDrawerHeightPx: number;
  rightAuxOpen: boolean;
}

function isActivityId(value: unknown): value is ActivityId {
  return typeof value === 'string' && VALID_ACTIVITIES.includes(value as ActivityId);
}

function isDrawerTab(value: unknown): value is DrawerTab {
  return typeof value === 'string' && VALID_DRAWER_TABS.includes(value as DrawerTab);
}

function defaultSidebarOpen(): boolean {
  if (typeof window === 'undefined') return true;
  return window.innerWidth >= 1280;
}

function isOverlayViewport(): boolean {
  if (typeof window === 'undefined') return false;
  return window.innerWidth < 1280;
}

function clampDrawerHeight(px: unknown): number {
  if (typeof px !== 'number' || !Number.isFinite(px)) return DEFAULT_DRAWER_HEIGHT_PX;
  return Math.min(MAX_DRAWER_HEIGHT_PX, Math.max(MIN_DRAWER_HEIGHT_PX, Math.round(px)));
}

function buildDefaults(): PersistedLayout {
  return {
    activeActivity: 'explorer',
    sidebarOpen: defaultSidebarOpen(),
    bottomDrawerOpen: false,
    bottomDrawerTab: 'console',
    bottomDrawerHeightPx: DEFAULT_DRAWER_HEIGHT_PX,
    rightAuxOpen: false,
  };
}

function loadLayoutFromStorage(): PersistedLayout {
  const defaults = buildDefaults();
  if (typeof localStorage === 'undefined') return defaults;
  try {
    const raw = localStorage.getItem(WORKBENCH_LAYOUT_STORAGE_KEY);
    if (!raw) return defaults;
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object') return defaults;
    const rec = parsed as Record<string, unknown>;
    return {
      activeActivity: isActivityId(rec['activeActivity']) ? rec['activeActivity'] : defaults.activeActivity,
      sidebarOpen: typeof rec['sidebarOpen'] === 'boolean' ? rec['sidebarOpen'] : defaults.sidebarOpen,
      bottomDrawerOpen:
        typeof rec['bottomDrawerOpen'] === 'boolean' ? rec['bottomDrawerOpen'] : defaults.bottomDrawerOpen,
      bottomDrawerTab: isDrawerTab(rec['bottomDrawerTab']) ? rec['bottomDrawerTab'] : defaults.bottomDrawerTab,
      bottomDrawerHeightPx: clampDrawerHeight(rec['bottomDrawerHeightPx']),
      rightAuxOpen: typeof rec['rightAuxOpen'] === 'boolean' ? rec['rightAuxOpen'] : defaults.rightAuxOpen,
    };
  } catch (err) {
    void err;
    return defaults;
  }
}

function saveLayoutToStorage(snapshot: PersistedLayout): void {
  if (typeof localStorage === 'undefined') return;
  try {
    localStorage.setItem(WORKBENCH_LAYOUT_STORAGE_KEY, JSON.stringify(snapshot));
  } catch (err) {
    void err;
  }
}

const CENTER_ROUTE_PREFIXES = ['/editor', '/debug', '/hardware', '/rewind', '/profile'] as const;

function normalizeRoutePath(url: string): string {
  const clean = (url || '').split('?')[0]?.split('#')[0] ?? '';
  return clean || '/';
}

@Injectable({ providedIn: 'root' })
export class WorkbenchLayoutStore {
  private readonly initial = loadLayoutFromStorage();

  public readonly activeActivity: WritableSignal<ActivityId> = signal<ActivityId>(this.initial.activeActivity);
  public readonly sidebarOpen: WritableSignal<boolean> = signal<boolean>(this.initial.sidebarOpen);
  public readonly bottomDrawerOpen: WritableSignal<boolean> = signal<boolean>(this.initial.bottomDrawerOpen);
  public readonly bottomDrawerTab: WritableSignal<DrawerTab> = signal<DrawerTab>(this.initial.bottomDrawerTab);
  public readonly bottomDrawerHeightPx: WritableSignal<number> = signal<number>(
    this.initial.bottomDrawerHeightPx
  );
  public readonly rightAuxOpen: WritableSignal<boolean> = signal<boolean>(this.initial.rightAuxOpen);
  public readonly lastCenterRoute: WritableSignal<string> = signal<string>('/editor');

  constructor() {
    try {
      let primed = false;
      effect(() => {
        const snapshot = this.snapshot();
        if (!primed) {
          primed = true;
          return;
        }
        saveLayoutToStorage(snapshot);
      });
    } catch (err) {
      void err;
    }
  }

  public focusActivity(id: ActivityId): void {
    this.activeActivity.set(id);
    if (id === 'explorer') {
      this.sidebarOpen.set(true);
      if (isOverlayViewport()) this.rightAuxOpen.set(false);
    } else if (isOverlayViewport()) {
      this.sidebarOpen.set(false);
    }
    this.persist();
  }

  public toggleSidebar(): void {
    const next = !this.sidebarOpen();
    this.sidebarOpen.set(next);
    if (next && isOverlayViewport()) this.rightAuxOpen.set(false);
    this.persist();
  }

  public openBottomDrawer(tab?: DrawerTab): void {
    if (tab !== undefined) {
      this.bottomDrawerTab.set(tab);
    }
    this.bottomDrawerOpen.set(true);
    this.persist();
  }

  public toggleBottomDrawer(): void {
    this.bottomDrawerOpen.update((open) => !open);
    this.persist();
  }

  public toggleRightAux(): void {
    const next = !this.rightAuxOpen();
    this.rightAuxOpen.set(next);
    if (next && isOverlayViewport()) this.sidebarOpen.set(false);
    this.persist();
  }

  public recordCenterRoute(url: string): void {
    const path = normalizeRoutePath(url);
    if (CENTER_ROUTE_PREFIXES.some((prefix) => path === prefix || path.startsWith(`${prefix}/`))) {
      this.lastCenterRoute.set(url);
    }
  }

  private snapshot(): PersistedLayout {
    return {
      activeActivity: this.activeActivity(),
      sidebarOpen: this.sidebarOpen(),
      bottomDrawerOpen: this.bottomDrawerOpen(),
      bottomDrawerTab: this.bottomDrawerTab(),
      bottomDrawerHeightPx: clampDrawerHeight(this.bottomDrawerHeightPx()),
      rightAuxOpen: this.rightAuxOpen(),
    };
  }

  private persist(): void {
    saveLayoutToStorage(this.snapshot());
  }
}
