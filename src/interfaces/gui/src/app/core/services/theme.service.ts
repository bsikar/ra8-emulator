import { Injectable, OnDestroy, computed, effect, signal } from '@angular/core';

export type ThemeMode = 'light' | 'dark' | 'system';
export type ResolvedTheme = 'light' | 'dark';

export const THEME_STORAGE_KEY = 'ra8.theme.v1';

const VALID_MODES: ReadonlySet<string> = new Set(['light', 'dark', 'system']);

function loadStoredThemeMode(): ThemeMode {
  if (typeof localStorage === 'undefined') return 'dark';
  try {
    const raw = localStorage.getItem(THEME_STORAGE_KEY);
    if (raw && VALID_MODES.has(raw)) return raw as ThemeMode;
  } catch (err) {
    void err;
  }
  return 'dark';
}

function querySystemLightMedia(): MediaQueryList | null {
  if (typeof window === 'undefined' || typeof window.matchMedia !== 'function') return null;
  try {
    return window.matchMedia('(prefers-color-scheme: light)');
  } catch (err) {
    void err;
    return null;
  }
}

@Injectable({ providedIn: 'root' })
export class ThemeService implements OnDestroy {
  private readonly mediaQuery: MediaQueryList | null = querySystemLightMedia();
  private readonly systemPrefersLight = signal<boolean>(Boolean(this.mediaQuery?.matches));
  private readonly mediaListener = (event: MediaQueryListEvent): void => {
    this.systemPrefersLight.set(Boolean(event.matches));
    this.applyDocumentTheme(this.resolvedTheme());
  };

  public readonly mode = signal<ThemeMode>(loadStoredThemeMode());

  public readonly resolvedTheme = computed<ResolvedTheme>(() => {
    const selected = this.mode();
    if (selected === 'system') {
      return this.systemPrefersLight() ? 'light' : 'dark';
    }
    return selected;
  });

  public readonly isDark = computed<boolean>(() => this.resolvedTheme() === 'dark');

  constructor() {
    if (this.mediaQuery) {
      if (typeof this.mediaQuery.addEventListener === 'function') {
        this.mediaQuery.addEventListener('change', this.mediaListener);
      } else if (typeof this.mediaQuery.addListener === 'function') {
        this.mediaQuery.addListener(this.mediaListener);
      }
    }
    this.applyDocumentTheme(this.resolvedTheme());
    effect(() => {
      this.applyDocumentTheme(this.resolvedTheme());
    });
  }

  public setMode(mode: ThemeMode): void {
    if (!VALID_MODES.has(mode)) return;
    this.mode.set(mode);
    this.persistMode(mode);
    this.applyDocumentTheme(this.resolvedTheme());
  }

  public resetDefault(): void {
    this.setMode('dark');
  }

  public applyDocumentTheme(resolved: ResolvedTheme, rootEl?: HTMLElement | null): void {
    const el = rootEl ?? (typeof document !== 'undefined' ? document.documentElement : null);
    if (!el) return;
    el.setAttribute('data-theme', resolved);
  }

  public ngOnDestroy(): void {
    if (!this.mediaQuery) return;
    if (typeof this.mediaQuery.removeEventListener === 'function') {
      this.mediaQuery.removeEventListener('change', this.mediaListener);
    } else if (typeof this.mediaQuery.removeListener === 'function') {
      this.mediaQuery.removeListener(this.mediaListener);
    }
  }

  private persistMode(mode: ThemeMode): void {
    if (typeof localStorage === 'undefined') return;
    try {
      localStorage.setItem(THEME_STORAGE_KEY, mode);
    } catch (err) {
      void err;
    }
  }
}
