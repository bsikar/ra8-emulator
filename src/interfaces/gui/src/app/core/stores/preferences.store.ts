import { Injectable, computed, effect, inject, signal } from '@angular/core';
import { CAP_TARGETS, type TargetEntry } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { ThemeService } from '../services/theme.service';
import {
  WORKBENCH_SCHEMES,
  type WorkbenchSchemeId,
  type WorkbenchSchemeSpec,
} from './preferences-schemes';

export { WORKBENCH_SCHEMES, type WorkbenchSchemeId, type WorkbenchSchemeSpec } from './preferences-schemes';

export type ProbeBindingIdentity = 'usb-serial-vid-pid' | 'uid-only' | 'os-port-path';
export type SwdConnectMode = 'under-reset' | 'normal' | 'hot-plug';
export type WorkbenchLayoutMode = 'split' | 'debugger' | 'board';

export interface WorkbenchPreferences {
  colorScheme: WorkbenchSchemeId;
  codeFontSizePx: number;
  dimZeroRegisters: boolean;
  checkpointEveryRounds: number;
  autoRecordOnAttach: boolean;
  probeBindingIdentity: ProbeBindingIdentity;
  autoRebindVcom: boolean;
  defaultSwdConnectMode: SwdConnectMode;
  toolchainZigPath: string;
  toolchainGdbPort: number;
  workbenchLayout: WorkbenchLayoutMode;
}

const PREFS_STORAGE_KEY = 'ra8.preferences.v1';

export function defaultWorkbenchPreferences(): WorkbenchPreferences {
  return {
    colorScheme: 'editorial-slate-vivid',
    codeFontSizePx: 12.5,
    dimZeroRegisters: true,
    checkpointEveryRounds: 64,
    autoRecordOnAttach: false,
    probeBindingIdentity: 'usb-serial-vid-pid',
    autoRebindVcom: true,
    defaultSwdConnectMode: 'under-reset',
    toolchainZigPath: 'zig',
    toolchainGdbPort: 3333,
    workbenchLayout: 'split',
  };
}

function clampFontSize(px: unknown): number {
  const num = typeof px === 'number' ? px : Number.parseFloat(String(px));
  if (!Number.isFinite(num)) return 12.5;
  return Math.min(15, Math.max(12, num));
}

function loadPreferences(): WorkbenchPreferences {
  const base = defaultWorkbenchPreferences();
  if (typeof localStorage === 'undefined') return base;
  try {
    const raw = localStorage.getItem(PREFS_STORAGE_KEY);
    if (!raw) return base;
    const parsed = JSON.parse(raw) as Partial<WorkbenchPreferences>;
    const validScheme = WORKBENCH_SCHEMES.some((s) => s.id === parsed.colorScheme)
      ? (parsed.colorScheme as WorkbenchSchemeId)
      : base.colorScheme;
    return {
      ...base,
      ...parsed,
      colorScheme: validScheme,
      codeFontSizePx: clampFontSize(parsed.codeFontSizePx ?? base.codeFontSizePx),
    };
  } catch (err) {
    void err;
    return base;
  }
}

@Injectable({ providedIn: 'root' })
export class PreferencesStore {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly theme = inject(ThemeService);

  public readonly schemes = WORKBENCH_SCHEMES;
  public readonly prefs = signal<WorkbenchPreferences>(loadPreferences());
  public readonly detectedProbes = signal<TargetEntry[]>([]);
  public readonly probeScanBusy = signal<boolean>(false);
  public readonly probeScanMessage = signal<string | null>(null);

  public readonly activeScheme = computed<WorkbenchSchemeSpec>(
    () => WORKBENCH_SCHEMES.find((s) => s.id === this.prefs().colorScheme) ?? WORKBENCH_SCHEMES[0]!
  );

  constructor() {
    this.applySchemeCssVars();
    effect(() => {
      this.theme.resolvedTheme();
      this.applySchemeCssVars();
    });
  }

  public patch(partial: Partial<WorkbenchPreferences>): void {
    this.prefs.update((cur) => {
      const next: WorkbenchPreferences = {
        ...cur,
        ...partial,
        codeFontSizePx:
          partial.codeFontSizePx !== undefined ? clampFontSize(partial.codeFontSizePx) : cur.codeFontSizePx,
      };
      this.persist(next);
      return next;
    });
    this.applySchemeCssVars();
  }

  public setWorkbenchLayout(mode: WorkbenchLayoutMode): void {
    this.patch({ workbenchLayout: mode });
  }

  public resetDefaults(): void {
    const defaults = defaultWorkbenchPreferences();
    this.prefs.set(defaults);
    this.persist(defaults);
    this.theme.resetDefault();
    this.applySchemeCssVars();
  }

  public applySchemeCssVars(rootEl?: HTMLElement | null): void {
    const el = rootEl ?? (typeof document !== 'undefined' ? document.documentElement : null);
    if (!el) return;
    const scheme = this.activeScheme();
    const palette = this.theme.resolvedTheme() === 'light' ? scheme.lightTokens : scheme.tokens;
    const fontPx = this.prefs().codeFontSizePx;
    el.style.setProperty('--es-tok-kw', palette.tokKw);
    el.style.setProperty('--es-tok-type', palette.tokType);
    el.style.setProperty('--es-tok-fn', palette.tokFn);
    el.style.setProperty('--es-tok-num', palette.tokNum);
    el.style.setProperty('--es-tok-id', palette.tokId);
    el.style.setProperty('--es-tok-cmt', palette.tokCmt);
    el.style.setProperty('--es-signal-cursor', palette.signalCursor);
    el.style.setProperty('--es-signal-nominal', palette.signalNominal);
    el.style.setProperty('--es-signal-fault', palette.signalFault);
    el.style.setProperty('--es-code-font-size', `${fontPx}px`);
  }

  public async rescanProbes(): Promise<TargetEntry[]> {
    const client = this.rpc.activeClient;
    if (!client || !this.rpc.isConnected()) {
      this.detectedProbes.set([]);
      this.probeScanMessage.set('Offline — connect to an emulator or HIL host to enumerate physical probes.');
      return [];
    }
    if (!this.rpc.hasCapability(CAP_TARGETS)) {
      this.detectedProbes.set([]);
      this.probeScanMessage.set('Connected session does not expose CAP_TARGETS physical probe enumeration.');
      return [];
    }
    this.probeScanBusy.set(true);
    try {
      const reply = await client.targetsList();
      this.detectedProbes.set(reply.targets);
      this.probeScanMessage.set(
        reply.targets.length > 0
          ? `Enumerated ${reply.targets.length} physical / remote target probe(s).`
          : 'No physical SWD / CMSIS-DAP / J-Link probes detected on host.'
      );
      return reply.targets;
    } catch (err) {
      this.rpc.reportError('Probe rescan failed', err);
      this.probeScanMessage.set(err instanceof Error ? err.message : String(err));
      return [];
    } finally {
      this.probeScanBusy.set(false);
    }
  }

  public exportSettingsJson(): string {
    return JSON.stringify(
      {
        version: 1,
        exportedAt: new Date().toISOString(),
        theme: this.theme.mode(),
        preferences: this.prefs(),
      },
      null,
      2
    );
  }

  private persist(value: WorkbenchPreferences): void {
    if (typeof localStorage === 'undefined') return;
    try {
      localStorage.setItem(PREFS_STORAGE_KEY, JSON.stringify(value));
    } catch (err) {
      this.rpc.noteOptionalError(err, 'Preferences storage');
    }
  }
}
