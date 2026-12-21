import {
  ChangeDetectionStrategy,
  Component,
  type ElementRef,
  OnDestroy,
  effect,
  inject,
  signal,
  untracked,
  viewChild,
} from '@angular/core';
import { CAP_SHELL } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { ThemeService } from '../../core/services/theme.service';
import { TerminalStore } from '../../core/stores/terminal.store';
import {
  type CachedTerminalView,
  TerminalViewCacheService,
  buildXtermTheme,
} from './terminal-view-cache.service';

@Component({
  selector: 'app-drawer-terminal-panel',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="term-panel" data-testid="drawer-terminal-panel">
      <div class="term-tabbar">
        <div class="term-tabs" role="tablist" aria-label="Host terminals">
          @for (tab of terminal.tabs(); track tab.id) {
            <div
              class="term-tab"
              role="tab"
              [class.is-active]="terminal.activeTabId() === tab.id"
              [attr.aria-selected]="terminal.activeTabId() === tab.id"
              [attr.data-testid]="'terminal-tab-' + tab.id"
            >
              <button type="button" class="tab-select mono" (click)="terminal.selectTab(tab.id)">
                <span>{{ tab.title }}</span>
                @if (tab.exited) {
                  <span class="exit-badge mono" data-allow-11px>[exit {{ tab.exitCode }}]</span>
                }
              </button>
              <button
                type="button"
                class="tab-close"
                [attr.aria-label]="'Close ' + tab.title"
                [attr.data-testid]="'terminal-tab-close-' + tab.id"
                (click)="closeTab(tab.id)"
              >
                ×
              </button>
            </div>
          }
        </div>
        <button
          type="button"
          class="new-btn"
          data-testid="terminal-new-tab-btn"
          [disabled]="!terminal.hasShellCap() || terminal.opening()"
          (click)="openNewTab()"
        >
          {{ terminal.opening() ? 'Opening…' : '+ New Terminal' }}
        </button>
      </div>

      @if (!terminal.hasShellCap()) {
        <div class="term-notice" data-testid="terminal-unavailable-notice">
          <span>
            Interactive host terminal requires starting <code class="mono">ra8_emulator serve</code> with
            <code class="mono">--allow-shell</code> in Full Control mode.
          </span>
          <button type="button" class="new-btn mono" (click)="copyServeCmd()">Copy command</button>
          @if (canSwitchToFullControl()) {
            <button type="button" class="new-btn" (click)="switchToFullControl()">Switch to Full Control</button>
          }
        </div>
      } @else if (terminal.activeTabId() === null) {
        <div class="term-notice" data-testid="terminal-empty-notice">
          <span>No active shell sessions.</span>
          <button type="button" class="new-btn" (click)="openNewTab()">Launch Shell</button>
          @if (terminal.lastError(); as err) {
            <span class="term-err mono" role="alert" data-testid="terminal-open-error">{{ err }}</span>
          }
        </div>
      } @else {
        <div class="term-stage" (click)="focusTerminal()">
          <div #xtermHost class="xterm-host" data-testid="terminal-xterm-host"></div>
          @if (fallbackOutput() !== null) {
            <pre class="fallback-pre mono" data-testid="terminal-fallback-output">{{ fallbackOutput() }}</pre>
          }
        </div>
      }
    </div>
  `,
  styles: [
    `
      :host { display: flex; flex-direction: column; height: 100%; min-height: 0; }
      .term-panel { display: flex; flex-direction: column; height: 100%; min-height: 0; background: var(--es-canvas); }
      .term-tabbar {
        display: flex; align-items: center; justify-content: space-between; gap: 8px;
        padding: 4px 10px; border-bottom: 1px solid var(--es-divider); background: var(--es-chrome-deep); flex-shrink: 0;
      }
      .term-tabs { display: flex; align-items: center; gap: 4px; min-width: 0; overflow-x: auto; }
      .term-tab {
        display: inline-flex; align-items: center; border: 1px solid var(--es-border);
        border-radius: var(--es-radius-sm); background: transparent;
      }
      .term-tab.is-active { background: var(--es-interactive); border-color: var(--es-signal-cursor); }
      .tab-select, .tab-close, .new-btn {
        border: 0; background: transparent; color: var(--es-text-primary);
        font-size: 12px; cursor: pointer; padding: 2px 7px;
      }
      .new-btn { border: 1px solid var(--es-border); border-radius: var(--es-radius-sm); background: var(--es-interactive); }
      .new-btn:disabled { opacity: 0.45; cursor: not-allowed; }
      .exit-badge { margin-left: 4px; font-size: 11px; color: var(--es-signal-fault); }
      .term-notice { display: flex; align-items: center; flex-wrap: wrap; gap: 10px; padding: 14px 16px; font-size: 12px; color: var(--es-text-muted); }
      .term-err { color: var(--es-signal-fault); }
      .term-stage { flex: 1; min-height: 0; position: relative; padding: 4px 8px; }
      .xterm-host { width: 100%; height: 100%; }
      .fallback-pre { margin: 0; font-size: 12px; color: var(--es-text-primary); white-space: pre-wrap; }
    `,
  ],
})
export class DrawerTerminalPanelComponent implements OnDestroy {
  protected readonly terminal = inject(TerminalStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly theme = inject(ThemeService);
  private readonly cache = inject(TerminalViewCacheService);
  private readonly xtermHost = viewChild<ElementRef<HTMLDivElement>>('xtermHost');

  protected readonly fallbackOutput = signal<string | null>(null);
  private resizeObserver: ResizeObserver | null = null;
  private fallbackUnsub: (() => void) | null = null;
  private attachedTabId: number | null = null;
  private activeView: CachedTerminalView | null = null;

  constructor() {
    effect(() => {
      const tabId = this.terminal.activeTabId();
      const host = this.xtermHost()?.nativeElement ?? null;
      untracked(() => { void this.attachTerminal(tabId, host); });
    });
    effect(() => {
      const resolved = this.theme.resolvedTheme();
      this.cache.applyTheme(resolved);
    });
    effect(() => {
      const openIds = new Set(this.terminal.tabs().map((t) => t.id));
      untracked(() => {
        if (this.activeView && !openIds.has(this.activeView.tabId)) {
          this.activeView = null;
          this.attachedTabId = null;
        }
        if (openIds.size === 0) this.cache.disposeAll();
      });
    });
  }

  public ngOnDestroy(): void {
    this.detachHostOnly();
  }

  protected canSwitchToFullControl(): boolean {
    return this.rpc.isConnected() && this.rpc.hasCapability(CAP_SHELL) && this.rpc.observeOnly() && !this.rpc.serverObserver();
  }

  protected switchToFullControl(): void {
    this.rpc.setObserveOnly(false);
    this.rpc.pushToast(
      this.rpc.observeOnly() ? 'Server enforces read-only Observer mode' : 'Switched to Full Control mode',
      'neutral'
    );
  }

  protected copyServeCmd(): void {
    const cmd = 'ra8_emulator serve --workspace <dir> --allow-shell';
    if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
      void navigator.clipboard.writeText(cmd);
    }
    this.rpc.pushToast('Copied terminal server command', 'neutral');
  }

  protected openNewTab(): void {
    const dims = this.activeView
      ? { cols: Math.max(20, this.activeView.term.cols), rows: Math.max(5, this.activeView.term.rows) }
      : { cols: 80, rows: 24 };
    void this.terminal.openTab(dims.cols, dims.rows);
  }

  protected focusTerminal(): void {
    this.activeView?.term.focus();
  }

  protected closeTab(id: number): void {
    if (this.activeView?.tabId === id) this.detachHostOnly();
    this.cache.dispose(id);
    void this.terminal.closeTab(id);
  }

  private async attachTerminal(tabId: number | null, host: HTMLDivElement | null): Promise<void> {
    if (tabId === this.attachedTabId && (host !== null || tabId === null)) return;
    this.detachHostOnly();
    if (tabId === null || !host) return;
    this.attachedTabId = tabId;

    const cached = this.cache.get(tabId);
    if (cached) {
      this.mountCachedView(cached, host);
      return;
    }

    try {
      const [xtermMod, fitMod] = await Promise.all([
        import('@xterm/xterm'),
        import('@xterm/addon-fit'),
      ]);
      const XtermTerminal = xtermMod.Terminal ?? xtermMod.default?.Terminal;
      const FitAddon = fitMod.FitAddon ?? fitMod.default?.FitAddon;
      if (!XtermTerminal || !FitAddon) throw new Error('xterm runtime unavailable');
      if (this.attachedTabId !== tabId) return;

      const container = document.createElement('div');
      container.style.width = '100%';
      container.style.height = '100%';
      host.replaceChildren(container);

      const term = new XtermTerminal({
        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
        fontSize: 12,
        cursorBlink: true,
        convertEol: false,
        theme: buildXtermTheme(this.theme.resolvedTheme()),
      });
      const fit = new FitAddon();
      term.loadAddon(fit);
      term.open(container);
      term.onData((chunk) => void this.terminal.write(tabId, chunk));
      const unsubscribeSink = this.terminal.registerSink(tabId, (chunk) => term.write(chunk));
      const view: CachedTerminalView = { tabId, term, fit, container, unsubscribeSink };
      this.cache.set(view);
      this.mountCachedView(view, host);
    } catch (err) {
      void err;
      this.fallbackOutput.set(this.terminal.getBufferedText(tabId));
      this.fallbackUnsub = this.terminal.registerSink(tabId, () => {
        this.fallbackOutput.set(this.terminal.getBufferedText(tabId));
      });
    }
  }

  private mountCachedView(view: CachedTerminalView, host: HTMLDivElement): void {
    this.activeView = view;
    this.fallbackOutput.set(null);
    if (view.container.parentElement !== host) host.replaceChildren(view.container);
    view.term.options.theme = buildXtermTheme(this.theme.resolvedTheme());
    this.fitAndSync(view);
    view.term.focus();
    if (typeof ResizeObserver !== 'undefined') {
      this.resizeObserver = new ResizeObserver(() => this.fitAndSync(view));
      this.resizeObserver.observe(host);
    }
    if (typeof requestAnimationFrame === 'function') {
      requestAnimationFrame(() => {
        if (this.attachedTabId === view.tabId && this.activeView === view) this.fitAndSync(view);
      });
    }
  }

  private fitAndSync(view: CachedTerminalView): void {
    try {
      view.fit.fit();
      void this.terminal.resize(view.tabId, Math.max(20, view.term.cols), Math.max(5, view.term.rows));
    } catch (err) {
      void err;
    }
  }

  private detachHostOnly(): void {
    this.fallbackUnsub?.();
    this.fallbackUnsub = null;
    this.resizeObserver?.disconnect();
    this.resizeObserver = null;
    this.activeView?.container.remove();
    this.activeView = null;
    this.attachedTabId = null;
    this.fallbackOutput.set(null);
  }
}
