import { TestBed } from '@angular/core/testing';
import { Router, provideRouter } from '@angular/router';
import { CAP_RECOVERY, CAP_TARGETS } from 'ra8-rpc-client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { appRoutes } from '../../src/app/app.routes';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { CommandModeStore } from '../../src/app/shell/command-mode.store';
import { ActivityBarComponent } from '../../src/app/workbench/activity-bar/activity-bar.component';
import { WorkbenchLayoutStore } from '../../src/app/workbench/workbench-layout.store';

describe('ActivityBarComponent', () => {
  beforeEach(() => {
    localStorage.clear();
    Object.defineProperty(window, 'innerWidth', { configurable: true, writable: true, value: 1440 });
  });

  afterEach(() => {
    localStorage.clear();
  });

  it('shows capability-gated items only when connected with matching capabilities', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const fixture = TestBed.createComponent(ActivityBarComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();
    const el: HTMLElement = fixture.nativeElement;

    expect(el.querySelector('[data-testid="activity-explorer"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-debug"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-hardware"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-rewind"]')).toBeNull();
    expect(el.querySelector('[data-testid="activity-profile"]')).toBeNull();
    expect(el.querySelector('[data-testid="activity-targets"]')).toBeNull();

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_RECOVERY | CAP_TARGETS);
    await fixture.whenStable();

    expect(el.querySelector('[data-testid="activity-rewind"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-profile"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="activity-targets"]')).toBeTruthy();
  });

  it('sets aria-current, navigates on click, supports roving keyboard focus, and opens settings', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const router = TestBed.inject(Router);
    const navSpy = vi.spyOn(router, 'navigateByUrl').mockResolvedValue(true);
    const cmdMode = TestBed.inject(CommandModeStore);
    const layout = TestBed.inject(WorkbenchLayoutStore);

    const fixture = TestBed.createComponent(ActivityBarComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();
    const el: HTMLElement = fixture.nativeElement;

    const explorerBtn = el.querySelector('[data-testid="activity-explorer"]') as HTMLButtonElement;
    const debugBtn = el.querySelector('[data-testid="activity-debug"]') as HTMLButtonElement;
    expect(explorerBtn.getAttribute('aria-current')).toBe('page');
    expect(debugBtn.getAttribute('aria-current')).toBeNull();

    explorerBtn.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', bubbles: true, cancelable: true }));
    await fixture.whenStable();
    expect(document.activeElement).toBe(debugBtn);

    debugBtn.click();
    await fixture.whenStable();
    expect(layout.activeActivity()).toBe('debug');
    expect(debugBtn.getAttribute('aria-current')).toBe('page');
    expect(navSpy).toHaveBeenCalledWith('/debug');

    (el.querySelector('[data-testid="activity-settings-btn"]') as HTMLButtonElement).click();
    expect(cmdMode.settingsOpen()).toBe(true);
  });
});
