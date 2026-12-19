import { TestBed } from '@angular/core/testing';
import { provideRouter } from '@angular/router';
import { RouterTestingHarness } from '@angular/router/testing';
import { Core } from 'ra8-rpc-client';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { appRoutes } from '../../src/app/app.routes';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { BoardStore } from '../../src/app/core/stores/board.store';
import { RecentElfRepository } from '../../src/app/core/stores/recent-elf-db';
import { RECENT_ELF_REPOSITORY, RecentElfStore } from '../../src/app/core/stores/recent-elf.store';
import { AppShellComponent } from '../../src/app/shell/app-shell.component';
import { WorkbenchLayoutStore } from '../../src/app/workbench/workbench-layout.store';

describe('AppShellComponent and lazy router', () => {
  const originalWidth = window.innerWidth;
  const originalHeight = window.innerHeight;

  beforeEach(() => {
    localStorage.clear();
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 1440 });
    Object.defineProperty(window, 'innerHeight', { configurable: true, writable: true, value: 900 });
  });

  afterEach(() => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: originalWidth });
    Object.defineProperty(window, 'innerHeight', { configurable: true, writable: true, value: originalHeight });
    localStorage.clear();
  });

  it('renders Editorial Slate workbench chrome with Activity Bar and Top Bar', async () => {
    TestBed.configureTestingModule({
      providers: [provideRouter(appRoutes)],
    });
    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelectorAll('[data-testid="window-dot"]').length).toBe(0);
    expect(el.textContent).not.toMatch(/obsidian|ra8 workbench/i);
    expect(el.querySelector('[data-testid="shell-topbar"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-bar"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="shell-statusbar"]')).toBeTruthy();
  });

  it('navigates across lazy routes and handles /console as a drawer intent', async () => {
    TestBed.configureTestingModule({
      providers: [provideRouter(appRoutes)],
    });
    const harness = await RouterTestingHarness.create('/launch');
    expect(harness.routeNativeElement?.textContent).toContain('Connect to Host');

    await harness.navigateByUrl('/debug');
    expect(harness.routeNativeElement?.textContent).toContain('CORE REGISTERS');

    const layout = TestBed.inject(WorkbenchLayoutStore);
    await harness.navigateByUrl('/console');
    expect(layout.bottomDrawerOpen()).toBe(true);
    expect(layout.bottomDrawerTab()).toBe('console');
    expect(harness.routeNativeElement?.textContent).toContain('CORE REGISTERS');

    await harness.navigateByUrl('/connect');
    expect(harness.routeNativeElement?.textContent).toContain('LIVE SESSIONS');

    await harness.navigateByUrl('/open');
    expect(harness.routeNativeElement?.textContent).toContain('WORKSPACE DIRECTORY');

    await harness.navigateByUrl('/import');
    expect(harness.routeNativeElement?.textContent).toContain('STAGED BUNDLE');

    await harness.navigateByUrl('/workspace/new');
    expect(harness.routeNativeElement?.textContent).toContain('TARGET BOARD PROFILE');
  });

  it('opens statusbar GDB/ctl connection popover and displays OBSERVE pill when read-only', async () => {
    TestBed.configureTestingModule({
      providers: [provideRouter(appRoutes)],
    });
    const rpc = TestBed.inject(RpcConnectionStore);
    rpc.connectionState.set('connected');
    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    (el.querySelector('[data-testid="statusbar-connection-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();

    expect(el.querySelector('[data-testid="connection-popover"]')).toBeTruthy();
    (el.querySelector('[data-testid="popover-observe-toggle"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="statusbar-observe-pill"]')?.textContent?.trim()).toBe('OBSERVE');
  });

  it('wires Vim statusbar pill, settings toggle, :ex prompt, and Extensions shortcut', async () => {
    TestBed.configureTestingModule({
      providers: [provideRouter(appRoutes)],
    });
    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    const vimBtn = el.querySelector('[data-testid="statusbar-vim"]') as HTMLButtonElement;
    expect(vimBtn.textContent?.trim()).toBe('VIM: OFF');

    vimBtn.click();
    await fixture.whenStable();
    expect(vimBtn.textContent?.trim()).toBe('VIM: NORMAL');

    window.dispatchEvent(new KeyboardEvent('keydown', { key: ':' }));
    await fixture.whenStable();
    const exInput = el.querySelector('[data-testid="vim-ex-input"]') as HTMLInputElement;
    expect(exInput).toBeTruthy();

    exInput.value = 'ext';
    exInput.dispatchEvent(new Event('input'));
    exInput.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="extensions-sheet-dialog"]')).toBeTruthy();
  });

  it('renders File > Open Recent entries and triggers Reload ELF via Ctrl+R', async () => {
    const repo = new RecentElfRepository(null);
    TestBed.configureTestingModule({
      providers: [provideRouter(appRoutes), { provide: RECENT_ELF_REPOSITORY, useValue: repo }],
    });
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const recentElf = TestBed.inject(RecentElfStore);

    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const validElf = new Uint8Array(64);
    validElf[0] = 0x7f;
    validElf[1] = 0x45;
    validElf[2] = 0x4c;
    validElf[3] = 0x46;
    validElf[4] = 1;
    validElf[5] = 1;
    validElf[6] = 1;
    const view = new DataView(validElf.buffer);
    view.setUint16(16, 2, true);
    view.setUint16(18, 40, true);
    view.setUint32(24, 0x0200_0201, true);

    rpc.connectionState.set('connected');
    let reloadCount = 0;
    board.loadElfFile = async () => {
      reloadCount += 1;
      return true;
    };

    await recentElf.recordLoadedElf({
      fileName: 'dropped.elf',
      core: Core.Cpu0,
      wsUrl: 'ws://127.0.0.1:4567',
      bytes: validElf,
    });
    fixture.detectChanges();
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    (el.querySelector('[data-testid="topbar-menu-btn"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    (el.querySelector('[data-testid="menu-file"]') as HTMLButtonElement).click();
    fixture.detectChanges();

    const recentBtn = el.querySelector('[data-testid="menuitem-recent-elf-0"]') as HTMLButtonElement;
    expect(recentBtn?.textContent).toContain('dropped.elf');
    expect((el.querySelector('[data-testid="menuitem-reload-elf"]') as HTMLButtonElement).disabled).toBe(false);

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'r', ctrlKey: true, cancelable: true }));
    await Promise.resolve();
    await fixture.whenStable();
    expect(reloadCount).toBe(1);
  });

  it('renders hamburger submenus, sidebar toggle, and panel keyboard shortcuts', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();
    const el: HTMLElement = fixture.nativeElement;
    const layout = TestBed.inject(WorkbenchLayoutStore);

    (el.querySelector('[data-testid="topbar-menu-btn"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="menu-run"]')).toBeTruthy();
    (el.querySelector('[data-testid="menu-run"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="menuitem-exec-run"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="menuitem-exec-over"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="menuitem-exec-into"]')).toBeTruthy();

    (el.querySelector('[data-testid="menu-edit"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="menuitem-exec-over"]')).toBeNull();
    expect(el.querySelector('[data-testid="menuitem-find-in-workspace"]')).toBeTruthy();

    expect(el.querySelector('[data-testid="workspace-explorer-panel"]')).toBeTruthy();
    (el.querySelector('[data-testid="toggle-sidebar-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="workspace-explorer-panel"]')).toBeNull();

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'b', ctrlKey: true, cancelable: true }));
    await fixture.whenStable();
    expect(layout.sidebarOpen()).toBe(true);

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'j', ctrlKey: true, cancelable: true }));
    await fixture.whenStable();
    expect(layout.bottomDrawerOpen()).toBe(true);
    expect(el.querySelector('[data-testid="bottom-drawer-host"] app-bottom-drawer')).toBeTruthy();
    expect(el.querySelector('[data-testid="bottom-drawer-host"]')?.textContent).toContain('UART SERIAL STREAM');

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'b', ctrlKey: true, altKey: true, cancelable: true }));
    await fixture.whenStable();
    expect(layout.rightAuxOpen()).toBe(true);
    expect(el.querySelector('[data-testid="right-aux-panel"] app-board-live-panel')).toBeTruthy();

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'x', ctrlKey: true, shiftKey: true, cancelable: true }));
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="ext-capabilities-status"]')?.textContent).toContain('RPC CAPABILITIES');
  });

  it('adapts across 768-959px sidebar overlay, docked >=960px, height<640px strip, and <768px mobile nav', async () => {
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 900 });
    Object.defineProperty(window, 'innerHeight', { configurable: true, writable: true, value: 768 });
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const fixture = TestBed.createComponent(AppShellComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();
    const el: HTMLElement = fixture.nativeElement;
    const layout = TestBed.inject(WorkbenchLayoutStore);

    expect(layout.sidebarOpen()).toBe(false);
    layout.toggleSidebar();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="workbench-overlay-backdrop"]')).toBeTruthy();
    (el.querySelector('[data-testid="workbench-overlay-backdrop"]') as HTMLElement).click();
    await fixture.whenStable();
    expect(layout.sidebarOpen()).toBe(false);

    Object.defineProperty(window, 'innerHeight', { configurable: true, writable: true, value: 580 });
    window.dispatchEvent(new Event('resize'));
    layout.openBottomDrawer('console');
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="bottom-drawer-collapsed-strip"]')).toBeTruthy();
    (el.querySelector('[data-testid="bottom-drawer-expand-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="bottom-drawer-host"]')).toBeTruthy();

    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 390 });
    Object.defineProperty(window, 'innerHeight', { configurable: true, writable: true, value: 844 });
    window.dispatchEvent(new Event('resize'));
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="mobile-bottom-nav"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-bar"]')).toBeNull();
    expect(el.querySelector('[data-testid="shell-statusbar"]')).toBeNull();
  });
});
