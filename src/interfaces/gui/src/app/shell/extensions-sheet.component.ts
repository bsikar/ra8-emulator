import { ChangeDetectionStrategy, Component, computed, inject, input, output, signal } from '@angular/core';
import { OFFICIAL_BOARD_PRESETS } from 'ra8-rpc-client';
import { STARTER_EXTENSION_MANIFEST } from '../core/extensions/extension-manifest';
import {
  QUICK_SCRIPT_PRESETS,
  type QuickScriptPreset,
  RA8_SCRIPT_API_DOCS,
} from '../core/extensions/extension-script-presets';
import {
  ExtensionStore,
  type ExtensionViewState,
  type ExtensionWorkerStatus,
} from '../core/extensions/extension.store';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { BoardStore } from '../core/stores/board.store';
import { PreferencesStore } from '../core/stores/preferences.store';
import { FocusTrapDirective } from '../shared/ui/focus-trap.directive';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { StatusDotComponent, type StatusTone } from '../shared/ui/status-dot.component';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';

interface CommandDisplay {
  command: string;
  title: string;
  keybinding?: string;
}

interface PanelDisplay {
  id: string;
  title: string;
  stateJson: string;
}

interface QuickOutputDisplay {
  ok: boolean;
  text: string;
  durationMs: number;
}

function buildManifestJsonSnippet(manifest = STARTER_EXTENSION_MANIFEST): string {
  const { mainSource: _ignored, ...rest } = manifest;
  return JSON.stringify(rest, null, 2);
}

function toSlug(raw: string): string {
  const clean = raw.toLowerCase().replace(/[^a-z0-9-]+/g, '-').replace(/^-+|-+$/g, '');
  return clean || 'quick-script';
}

@Component({
  selector: 'app-extensions-sheet',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [FocusTrapDirective, SectionKickerComponent, StatusDotComponent, TonalButtonComponent],
  templateUrl: './extensions-sheet.component.html',
  styleUrl: './extensions-sheet.component.css',
})
export class ExtensionsSheetComponent {
  public readonly open = input<boolean>(false);
  public readonly closed = output<void>();

  protected readonly extStore = inject(ExtensionStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly board = inject(BoardStore);
  private readonly prefs = inject(PreferencesStore);

  protected readonly presets = QUICK_SCRIPT_PRESETS;
  protected readonly apiDocs = RA8_SCRIPT_API_DOCS;
  protected readonly activeTab = signal<'extensions' | 'quick-script'>('extensions');
  protected readonly apiDocsOpen = signal<boolean>(false);
  protected readonly drawerOpen = signal<boolean>(false);
  protected readonly manifestJsonText = signal<string>(buildManifestJsonSnippet());
  protected readonly workerJsText = signal<string>(STARTER_EXTENSION_MANIFEST.mainSource);
  protected readonly drawerError = signal<string | null>(null);

  protected readonly quickScriptName = signal<string>(QUICK_SCRIPT_PRESETS[0]!.suggestedName);
  protected readonly quickScriptCode = signal<string>(QUICK_SCRIPT_PRESETS[0]!.code);
  protected readonly quickRunning = signal<boolean>(false);
  protected readonly quickOutput = signal<QuickOutputDisplay | null>(null);

  protected readonly rpcStatusSummary = computed<string>(() =>
    this.rpc.isConnected() ? this.rpc.capabilitiesSummary() : 'Offline (no daemon attached)'
  );
  protected readonly boardPacksSummary = computed<string>(
    () => `${OFFICIAL_BOARD_PRESETS.length} official · ${this.board.savedBoards().length} custom`
  );
  protected readonly toolchainSummary = computed<string>(() => {
    const p = this.prefs.prefs();
    return `${p.toolchainZigPath} · GDB :${p.toolchainGdbPort}`;
  });

  protected toggleDrawer(): void {
    this.drawerError.set(null);
    this.drawerOpen.update((v) => !v);
  }

  protected prefillTemplate(): void {
    this.drawerError.set(null);
    this.manifestJsonText.set(buildManifestJsonSnippet());
    this.workerJsText.set(STARTER_EXTENSION_MANIFEST.mainSource);
  }

  protected editExtension(ext: ExtensionViewState): void {
    this.drawerError.set(null);
    this.manifestJsonText.set(buildManifestJsonSnippet(ext.manifest));
    this.workerJsText.set(ext.manifest.mainSource);
    this.activeTab.set('extensions');
    this.drawerOpen.set(true);
  }

  protected applyPreset(preset: QuickScriptPreset): void {
    this.quickScriptName.set(preset.suggestedName);
    this.quickScriptCode.set(preset.code);
    this.quickOutput.set(null);
  }

  protected async runQuickScript(): Promise<void> {
    if (this.quickRunning()) return;
    this.drawerError.set(null);
    this.quickRunning.set(true);
    try {
      const res = await this.extStore.runQuickScript(this.quickScriptCode());
      const text = res.ok
        ? JSON.stringify(res.result ?? null, null, 2)
        : res.error || 'Script failed';
      this.quickOutput.set({ ok: res.ok, text, durationMs: res.durationMs });
    } finally {
      this.quickRunning.set(false);
    }
  }

  protected async saveQuickScriptAsExtension(): Promise<void> {
    this.drawerError.set(null);
    const slug = toSlug(this.quickScriptName());
    const cmdId = `user.${slug}.run`;
    const panelId = `${cmdId}.out`;
    const body = this.quickScriptCode();
    const record = {
      id: `user.${slug}`,
      name: slug,
      publisher: 'user',
      displayName: this.quickScriptName().trim() || slug,
      version: '0.1.0',
      description: 'Saved from Quick Script runner.',
      activationEvents: ['onStartupFinished'],
      contributes: {
        commands: [{ command: cmdId, title: `Run ${slug}`, category: 'Scripts' }],
        keybindings: [],
        panels: [{ id: panelId, title: 'Script Output', location: 'panel' }],
      },
      mainSource: [
        'async function activate() {',
        `  await ra8.commands.registerCommand('${cmdId}', async () => {`,
        '    const result = await (async () => {',
        body,
        '    })();',
        `    await ra8.views.postPanelState('${panelId}', { result: result ?? null });`,
        `    await ra8.window.showInformationMessage('Ran ${slug}');`,
        '    return result;',
        '  });',
        '}',
      ].join('\n'),
    };
    const res = await this.extStore.installExtension(record, { enable: true });
    if (!res.ok) {
      this.drawerError.set((res.errors ?? ['Save failed']).join('; '));
      return;
    }
    this.activeTab.set('extensions');
  }

  protected onQuickScriptKeyDown(event: KeyboardEvent): void {
    if ((event.ctrlKey || event.metaKey) && event.key === 'Enter') {
      event.preventDefault();
      void this.runQuickScript();
    }
  }

  protected async loadExampleTemplate(): Promise<void> {
    this.drawerError.set(null);
    await this.extStore.installStarterExample();
  }

  protected async installFromDrawer(): Promise<void> {
    this.drawerError.set(null);
    let parsed: unknown;
    try {
      parsed = JSON.parse(this.manifestJsonText());
    } catch (err) {
      this.drawerError.set(`Invalid manifest JSON: ${err instanceof Error ? err.message : String(err)}`);
      return;
    }
    if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
      this.drawerError.set('Manifest JSON must be an object');
      return;
    }
    const record = { ...(parsed as Record<string, unknown>) };
    const js = this.workerJsText().trim();
    if (js.length > 0) record['mainSource'] = js;
    const res = await this.extStore.installExtension(record, { enable: true });
    if (!res.ok) {
      this.drawerError.set((res.errors ?? ['Extension installation failed']).join('; '));
      return;
    }
    this.drawerOpen.set(false);
  }

  protected toggleEnabled(ext: ExtensionViewState): void {
    if (ext.enabled) this.extStore.disableExtension(ext.manifest.id);
    else void this.extStore.enableExtension(ext.manifest.id);
  }

  protected runCommand(commandId: string): void {
    void this.extStore.executeContributedCommand(commandId).catch((err) => {
      this.rpc.reportError('Extension command failed', err);
    });
  }

  protected commandsFor(ext: ExtensionViewState): CommandDisplay[] {
    const kbMap = new Map(ext.manifest.contributes.keybindings.map((kb) => [kb.command, kb.key]));
    const out: CommandDisplay[] = ext.manifest.contributes.commands.map((c) => ({
      command: c.command,
      title: c.title,
      keybinding: kbMap.get(c.command),
    }));
    const seen = new Set(out.map((c) => c.command));
    for (const dyn of ext.registeredWorkerCommands) {
      if (!seen.has(dyn)) out.push({ command: dyn, title: dyn });
    }
    return out;
  }

  protected panelsFor(ext: ExtensionViewState): PanelDisplay[] {
    const out: PanelDisplay[] = [];
    for (const panel of ext.manifest.contributes.panels) {
      const state = ext.panelStates[panel.id];
      if (state !== undefined) {
        out.push({ id: panel.id, title: panel.title, stateJson: JSON.stringify(state, null, 2) });
      }
    }
    return out;
  }

  protected workerTone(status: ExtensionWorkerStatus): StatusTone {
    if (status === 'active') return 'nominal';
    if (status === 'activating') return 'cursor';
    if (status === 'error') return 'fault';
    return 'muted';
  }

  protected onManifestInput(e: Event): void {
    if (e.target instanceof HTMLTextAreaElement) this.manifestJsonText.set(e.target.value);
  }
  protected onJsInput(e: Event): void {
    if (e.target instanceof HTMLTextAreaElement) this.workerJsText.set(e.target.value);
  }
  protected onQuickScriptInput(e: Event): void {
    if (e.target instanceof HTMLTextAreaElement) this.quickScriptCode.set(e.target.value);
  }
  protected onQuickScriptNameInput(e: Event): void {
    if (e.target instanceof HTMLInputElement) this.quickScriptName.set(e.target.value);
  }
}
