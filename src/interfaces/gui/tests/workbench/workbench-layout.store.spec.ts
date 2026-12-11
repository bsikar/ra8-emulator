import { TestBed } from '@angular/core/testing';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import {
  DEFAULT_DRAWER_HEIGHT_PX,
  WORKBENCH_LAYOUT_STORAGE_KEY,
  WorkbenchLayoutStore,
} from '../../src/app/workbench/workbench-layout.store';

describe('WorkbenchLayoutStore', () => {
  const originalWidth = window.innerWidth;

  beforeEach(() => {
    localStorage.clear();
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 1440 });
  });

  afterEach(() => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: originalWidth });
    localStorage.clear();
  });

  it('uses desktop defaults when innerWidth >= 1280 and collapses sidebar below 1280', () => {
    TestBed.configureTestingModule({});
    const desktop = TestBed.inject(WorkbenchLayoutStore);
    expect(desktop.activeActivity()).toBe('explorer');
    expect(desktop.sidebarOpen()).toBe(true);
    expect(desktop.bottomDrawerOpen()).toBe(false);
    expect(desktop.bottomDrawerTab()).toBe('console');
    expect(desktop.bottomDrawerHeightPx()).toBe(DEFAULT_DRAWER_HEIGHT_PX);
    expect(desktop.rightAuxOpen()).toBe(false);

    TestBed.resetTestingModule();
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 1024 });
    TestBed.configureTestingModule({});
    const compact = TestBed.inject(WorkbenchLayoutStore);
    expect(compact.sidebarOpen()).toBe(false);
  });

  it('persists state across instances and tolerates corrupt storage', () => {
    TestBed.configureTestingModule({});
    const store = TestBed.inject(WorkbenchLayoutStore);
    store.focusActivity('debug');
    store.openBottomDrawer('terminal');
    store.bottomDrawerHeightPx.set(320);
    store.toggleRightAux();
    TestBed.flushEffects();

    const raw = localStorage.getItem(WORKBENCH_LAYOUT_STORAGE_KEY);
    expect(raw).toBeTruthy();

    TestBed.resetTestingModule();
    TestBed.configureTestingModule({});
    const restored = TestBed.inject(WorkbenchLayoutStore);
    expect(restored.activeActivity()).toBe('debug');
    expect(restored.bottomDrawerOpen()).toBe(true);
    expect(restored.bottomDrawerTab()).toBe('terminal');
    expect(restored.bottomDrawerHeightPx()).toBe(320);
    expect(restored.rightAuxOpen()).toBe(true);

    localStorage.setItem(WORKBENCH_LAYOUT_STORAGE_KEY, '{not-json');
    TestBed.resetTestingModule();
    TestBed.configureTestingModule({});
    const fallback = TestBed.inject(WorkbenchLayoutStore);
    expect(fallback.activeActivity()).toBe('explorer');
    expect(fallback.bottomDrawerTab()).toBe('console');
  });

  it('keeps sidebar and right aux mutually exclusive below 1280px', () => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 1024 });
    TestBed.configureTestingModule({});
    const store = TestBed.inject(WorkbenchLayoutStore);

    store.toggleSidebar();
    expect(store.sidebarOpen()).toBe(true);
    expect(store.rightAuxOpen()).toBe(false);

    store.toggleRightAux();
    expect(store.rightAuxOpen()).toBe(true);
    expect(store.sidebarOpen()).toBe(false);

    store.toggleBottomDrawer();
    expect(store.bottomDrawerOpen()).toBe(true);
    store.toggleBottomDrawer();
    expect(store.bottomDrawerOpen()).toBe(false);
  });
});
