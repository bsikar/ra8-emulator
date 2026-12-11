import { TestBed } from '@angular/core/testing';
import { CAP_RECOVERY, Core } from 'ra8-rpc-client';
import { beforeEach, describe, expect, it } from 'vitest';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { ConsoleStore } from '../../src/app/core/stores/console.store';
import { BottomDrawerAutoOpenService } from '../../src/app/workbench/bottom-drawer/bottom-drawer-auto-open.service';
import { BottomDrawerComponent } from '../../src/app/workbench/bottom-drawer/bottom-drawer.component';
import {
  DEFAULT_DRAWER_HEIGHT_PX,
  MIN_DRAWER_HEIGHT_PX,
  WORKBENCH_LAYOUT_STORAGE_KEY,
  WorkbenchLayoutStore,
} from '../../src/app/workbench/workbench-layout.store';

function pointerEvt(type: string, init: MouseEventInit): Event {
  return Object.assign(new MouseEvent(type, { bubbles: true, ...init }), { pointerId: 1 });
}

describe('BottomDrawerComponent & BottomDrawerAutoOpenService', () => {
  beforeEach(() => {
    localStorage.clear();
    Object.defineProperty(window, 'innerHeight', { configurable: true, value: 1000 });
    TestBed.configureTestingModule({});
  });

  it('exposes ARIA tablist semantics, functional Console/UART stream, placeholders, and capability-aware Rewind', async () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const consoleStore = TestBed.inject(ConsoleStore);
    const layout = TestBed.inject(WorkbenchLayoutStore);

    layout.openBottomDrawer('console');
    rpc.connectionState.set('connected');
    consoleStore.pushUartEvent({
      core: Core.Cpu0,
      channel: 8,
      virtualNs: 1_000_000n,
      bytes: new TextEncoder().encode('uart ready'),
    });

    const fixture = TestBed.createComponent(BottomDrawerComponent);
    fixture.detectChanges();
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    const tablist = el.querySelector('[role="tablist"]');
    const tabs = Array.from(el.querySelectorAll('[role="tab"]')) as HTMLButtonElement[];
    expect(tablist).not.toBeNull();
    expect(tabs.length).toBe(5);
    expect(tabs[0]?.getAttribute('aria-selected')).toBe('true');
    expect(el.querySelector('[role="tabpanel"]')?.getAttribute('aria-labelledby')).toBe(tabs[0]?.id);
    expect(el.textContent).toContain('uart ready');
    expect(el.querySelector('[data-testid="console-tx-input"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="console-trigger-input"]')).not.toBeNull();

    // Roving keyboard navigation across tabs
    tabs[0]!.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowRight', bubbles: true }));
    fixture.detectChanges();
    expect(layout.bottomDrawerTab()).toBe('build');
    expect(el.querySelector('[data-testid="drawer-build-panel"]')).not.toBeNull();

    (el.querySelector('[data-testid="bottom-drawer-tab-problems"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="drawer-problems-panel"]')).not.toBeNull();

    (el.querySelector('[data-testid="bottom-drawer-tab-terminal"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="drawer-terminal-panel"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="terminal-unavailable-notice"]')).not.toBeNull();

    // Rewind shows notice without CAP_RECOVERY, then transport bar with CAP_RECOVERY
    (el.querySelector('[data-testid="bottom-drawer-tab-rewind"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="drawer-rewind-notice"]')).not.toBeNull();
    expect(el.querySelector('app-rewind-transport-bar')).toBeNull();

    rpc.serverCaps.set(CAP_RECOVERY);
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="drawer-rewind-notice"]')).toBeNull();
    expect(el.querySelector('[data-testid="drawer-rewind-scrubber"]')).not.toBeNull();
    expect(el.querySelector('app-rewind-transport-bar')).not.toBeNull();
  });

  it('clamps and persists resized height (120px..70vh) and supports maximize/restore', async () => {
    const layout = TestBed.inject(WorkbenchLayoutStore);
    layout.openBottomDrawer('console');

    const fixture = TestBed.createComponent(BottomDrawerComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;
    const handle = el.querySelector('[data-testid="bottom-drawer-resize-handle"]') as HTMLElement;
    expect(layout.bottomDrawerHeightPx()).toBe(DEFAULT_DRAWER_HEIGHT_PX);

    // Drag up by 160px -> 240 + 160 = 400
    handle.dispatchEvent(pointerEvt('pointerdown', { button: 0, clientY: 500 }));
    handle.dispatchEvent(pointerEvt('pointermove', { clientY: 340 }));
    handle.dispatchEvent(pointerEvt('pointerup', { clientY: 340 }));
    fixture.detectChanges();
    expect(layout.bottomDrawerHeightPx()).toBe(400);

    // Drag way up -> clamped to 70vh (700px)
    handle.dispatchEvent(pointerEvt('pointerdown', { button: 0, clientY: 500 }));
    handle.dispatchEvent(pointerEvt('pointermove', { clientY: 0 }));
    handle.dispatchEvent(pointerEvt('pointerup', { clientY: 0 }));
    fixture.detectChanges();
    expect(layout.bottomDrawerHeightPx()).toBe(700);

    // Drag way down -> clamped to 120px
    handle.dispatchEvent(pointerEvt('pointerdown', { button: 0, clientY: 500 }));
    handle.dispatchEvent(pointerEvt('pointermove', { clientY: 1400 }));
    handle.dispatchEvent(pointerEvt('pointerup', { clientY: 1400 }));
    fixture.detectChanges();
    expect(layout.bottomDrawerHeightPx()).toBe(MIN_DRAWER_HEIGHT_PX);

    // Maximize -> 700px without overwriting stored restored height, Restore -> back to stored height
    const maxBtn = el.querySelector('[data-testid="bottom-drawer-maximize"]') as HTMLButtonElement;
    maxBtn.click();
    fixture.detectChanges();
    expect(el.style.height).toBe('700px');
    expect(layout.bottomDrawerHeightPx()).toBe(MIN_DRAWER_HEIGHT_PX);

    maxBtn.click();
    fixture.detectChanges();
    expect(el.style.height).toBe(`${MIN_DRAWER_HEIGHT_PX}px`);

    // Check persistence in localStorage
    await fixture.whenStable();
    const raw = localStorage.getItem(WORKBENCH_LAYOUT_STORAGE_KEY);
    expect(raw).toBeTruthy();
    expect((JSON.parse(raw!) as { bottomDrawerHeightPx: number }).bottomDrawerHeightPx).toBe(MIN_DRAWER_HEIGHT_PX);
  });

  it('auto-opens on first UART byte of a session unless explicitly closed by user', () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const layout = TestBed.inject(WorkbenchLayoutStore);
    TestBed.inject(BottomDrawerAutoOpenService);

    expect(layout.bottomDrawerOpen()).toBe(false);

    // First UART byte auto-opens console drawer
    rpc.uart$.next({ core: Core.Cpu0, channel: 8, virtualNs: 10n, bytes: new TextEncoder().encode('hi') });
    expect(layout.bottomDrawerOpen()).toBe(true);
    expect(layout.bottomDrawerTab()).toBe('console');

    // User closes via the drawer close button
    const fixture = TestBed.createComponent(BottomDrawerComponent);
    fixture.detectChanges();
    (fixture.nativeElement.querySelector('[data-testid="bottom-drawer-close"]') as HTMLButtonElement).click();
    expect(layout.bottomDrawerOpen()).toBe(false);

    // Subsequent UART bytes in the same session do NOT re-open it
    rpc.uart$.next({ core: Core.Cpu0, channel: 8, virtualNs: 20n, bytes: new TextEncoder().encode('more') });
    expect(layout.bottomDrawerOpen()).toBe(false);

    // New session resets the explicit-close suppression
    rpc.sessionChanged$.next(true);
    rpc.uart$.next({ core: Core.Cpu0, channel: 8, virtualNs: 30n, bytes: new TextEncoder().encode('new') });
    expect(layout.bottomDrawerOpen()).toBe(true);
    expect(layout.bottomDrawerTab()).toBe('console');

    // Closing via toggleBottomDrawer (e.g. shortcut) also suppresses auto-open after effect flush
    layout.toggleBottomDrawer();
    TestBed.flushEffects();
    expect(layout.bottomDrawerOpen()).toBe(false);
    rpc.uart$.next({ core: Core.Cpu0, channel: 8, virtualNs: 40n, bytes: new TextEncoder().encode('later') });
    expect(layout.bottomDrawerOpen()).toBe(false);
  });
});
