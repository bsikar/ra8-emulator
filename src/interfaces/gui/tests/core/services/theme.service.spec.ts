import { TestBed } from '@angular/core/testing';
import { THEME_STORAGE_KEY, ThemeService } from '../../../src/app/core/services/theme.service';

interface MockMediaQueryList {
  matches: boolean;
  media: string;
  addEventListener: (type: string, cb: (evt: MediaQueryListEvent) => void) => void;
  removeEventListener: (type: string, cb: (evt: MediaQueryListEvent) => void) => void;
  trigger: (matches: boolean) => void;
}

function installMatchMediaMock(initialLight: boolean): MockMediaQueryList {
  const listeners = new Set<(evt: MediaQueryListEvent) => void>();
  const mql: MockMediaQueryList = {
    matches: initialLight,
    media: '(prefers-color-scheme: light)',
    addEventListener: (_type, cb) => listeners.add(cb),
    removeEventListener: (_type, cb) => listeners.delete(cb),
    trigger: (nextMatches: boolean) => {
      mql.matches = nextMatches;
      const evt = { matches: nextMatches, media: mql.media } as MediaQueryListEvent;
      for (const cb of listeners) cb(evt);
    },
  };
  Object.defineProperty(window, 'matchMedia', {
    configurable: true,
    writable: true,
    value: () => mql,
  });
  return mql;
}

describe('ThemeService', () => {
  beforeEach(() => {
    localStorage.clear();
    document.documentElement.removeAttribute('data-theme');
  });

  it('defaults to dark, persists light/dark/system choices, and updates documentElement data-theme', () => {
    installMatchMediaMock(false);
    TestBed.configureTestingModule({});
    const svc = TestBed.inject(ThemeService);

    expect(svc.mode()).toBe('dark');
    expect(svc.resolvedTheme()).toBe('dark');
    expect(svc.isDark()).toBe(true);
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');

    svc.setMode('light');
    expect(svc.mode()).toBe('light');
    expect(svc.resolvedTheme()).toBe('light');
    expect(svc.isDark()).toBe(false);
    expect(localStorage.getItem(THEME_STORAGE_KEY)).toBe('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('light');

    TestBed.resetTestingModule();
    TestBed.configureTestingModule({});
    const restored = TestBed.inject(ThemeService);
    expect(restored.mode()).toBe('light');
    expect(restored.resolvedTheme()).toBe('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('light');
  });

  it('reacts to window.matchMedia prefers-color-scheme changes when mode is system', () => {
    const mql = installMatchMediaMock(true);
    TestBed.configureTestingModule({});
    const svc = TestBed.inject(ThemeService);

    svc.setMode('system');
    expect(svc.resolvedTheme()).toBe('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('light');

    mql.trigger(false);
    expect(svc.resolvedTheme()).toBe('dark');
    expect(svc.isDark()).toBe(true);
    expect(document.documentElement.getAttribute('data-theme')).toBe('dark');

    mql.trigger(true);
    expect(svc.resolvedTheme()).toBe('light');
    expect(document.documentElement.getAttribute('data-theme')).toBe('light');
  });
});
