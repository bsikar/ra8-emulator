import { Injectable } from '@angular/core';
import type { FitAddon } from '@xterm/addon-fit';
import type { Terminal } from '@xterm/xterm';

export interface CachedTerminalView {
  tabId: number;
  term: Terminal;
  fit: FitAddon;
  container: HTMLDivElement;
  unsubscribeSink: () => void;
}

/** Builds a theme-matched 16-color ANSI palette for xterm.js in dark and light modes. */
export function buildXtermTheme(resolved: 'dark' | 'light') {
  const style = typeof getComputedStyle === 'function' && typeof document !== 'undefined'
    ? getComputedStyle(document.documentElement)
    : null;
  const read = (name: string, fb: string) => style?.getPropertyValue(name).trim() || fb;
  const isLight = resolved === 'light';
  return {
    background: read('--es-canvas', isLight ? '#f4f6fa' : '#10131a'),
    foreground: read('--es-text-primary', isLight ? '#182030' : '#dce3f0'),
    cursor: read('--es-signal-cursor', isLight ? '#2b5ca8' : '#b8c4d9'),
    selectionBackground: read('--es-interactive', isLight ? '#d8e2f3' : '#2a3345'),
    black: isLight ? '#182030' : '#161b26',
    red: isLight ? '#b42318' : '#f07178',
    green: isLight ? '#067647' : '#8fd4a0',
    yellow: isLight ? '#b54708' : '#e5c07b',
    blue: isLight ? '#1d4ed8' : '#7aa2f7',
    magenta: isLight ? '#7e22ce' : '#c792ea',
    cyan: isLight ? '#0e7490' : '#7dcfff',
    white: isLight ? '#475467' : '#c0caf5',
    brightBlack: isLight ? '#667085' : '#6f7b94',
    brightRed: isLight ? '#d92d20' : '#ff8c93',
    brightGreen: isLight ? '#079455' : '#a9e6b8',
    brightYellow: isLight ? '#dc6803' : '#f2d08f',
    brightBlue: isLight ? '#2563eb' : '#96b8ff',
    brightMagenta: isLight ? '#9333ea' : '#d8b4fe',
    brightCyan: isLight ? '#0891b2' : '#9be2ff',
    brightWhite: isLight ? '#0f172a' : '#f1f5f9',
  };
}

/** Keeps live xterm.js instances alive across drawer toggles and tab switches. */
@Injectable({ providedIn: 'root' })
export class TerminalViewCacheService {
  private readonly views = new Map<number, CachedTerminalView>();

  public get(tabId: number): CachedTerminalView | undefined {
    return this.views.get(tabId);
  }

  public set(view: CachedTerminalView): void {
    const existing = this.views.get(view.tabId);
    if (existing && existing !== view) this.dispose(view.tabId);
    this.views.set(view.tabId, view);
  }

  public applyTheme(resolved: 'dark' | 'light'): void {
    const next = buildXtermTheme(resolved);
    for (const view of this.views.values()) {
      view.term.options.theme = next;
    }
  }

  public dispose(tabId: number): void {
    const view = this.views.get(tabId);
    if (!view) return;
    this.views.delete(tabId);
    view.unsubscribeSink();
    view.container.remove();
    view.term.dispose();
  }

  public disposeAll(): void {
    for (const id of Array.from(this.views.keys())) {
      this.dispose(id);
    }
  }
}
