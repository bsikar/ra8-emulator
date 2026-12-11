import { TestBed } from '@angular/core/testing';
import { provideRouter } from '@angular/router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { appRoutes } from '../../../src/app/app.routes';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { TAB_LOCK_CONFLICT_MESSAGE } from '../../../src/app/core/rpc/tab-lock.service';
import { WorkspaceStore } from '../../../src/app/core/stores/workspace.store';
import { OfflineElfBufferStore } from '../../../src/app/workbench/start/offline-elf-buffer.store';
import { StartTabComponent } from '../../../src/app/workbench/start/start-tab.component';

describe('StartTabComponent', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    localStorage.clear();
  });

  it('renders 3 primary cards, drop zone, and Recent actions (Pin, Open, Remove)', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const workspace = TestBed.inject(WorkspaceStore);
    workspace.recordRecentWorkspace({
      id: 'ws-demo',
      name: 'Demo Firmware',
      path: '~/work/demo',
      wsUrl: 'ws://127.0.0.1:4567',
      pinned: false,
      targetModel: 'RA8D2',
    });

    const fixture = TestBed.createComponent(StartTabComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="start-card-debug-elf"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="start-card-open-workspace"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="start-card-connect-host"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="start-drop-zone"]')).toBeTruthy();

    (el.querySelector('[data-testid="workspace-pin-ws-demo"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(workspace.recentWorkspaces()[0]?.pinned).toBe(true);

    (el.querySelector('[data-testid="workspace-remove-ws-demo"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(workspace.recentWorkspaces().length).toBe(0);
    expect(el.querySelector('[data-testid="launch-empty-state"]')).toBeTruthy();
  });

  it('shows inline offline ELF panel with copyable serve command, spinner, and cancel button', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const buffer = TestBed.inject(OfflineElfBufferStore);
    vi.spyOn(rpc, 'connect').mockResolvedValue(false);

    const fixture = TestBed.createComponent(StartTabComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    await buffer.loadOrBufferElf({
      fileName: 'sensor.elf',
      bytes: new Uint8Array([0x7f, 0x45, 0x4c, 0x46, 1, 1, 0, 0]),
    });
    fixture.detectChanges();
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="offline-elf-panel"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="offline-elf-spinner"]')).toBeTruthy();
    expect(el.querySelector('[data-testid="offline-elf-cmd"]')?.textContent).toContain(
      'ra8_emulator serve --listen tcp:127.0.0.1:4567'
    );

    (el.querySelector('[data-testid="offline-elf-cancel-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="offline-elf-panel"]')).toBeNull();
  });

  it('shows Take Control button on multi-tab lock conflict and invokes rpc.takeControl', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const takeSpy = vi.spyOn(rpc, 'takeControl').mockResolvedValue(true);

    rpc.lockConflictUrl.set('ws://127.0.0.1:4567');
    rpc.errorMessage.set(TAB_LOCK_CONFLICT_MESSAGE);
    rpc.connectionState.set('error');

    const fixture = TestBed.createComponent(StartTabComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="launch-error"]')?.textContent).toContain(TAB_LOCK_CONFLICT_MESSAGE);
    const btn = el.querySelector('[data-testid="start-take-control-btn"]') as HTMLButtonElement;
    expect(btn).toBeTruthy();
    btn.click();
    await fixture.whenStable();
    expect(takeSpy).toHaveBeenCalledWith('ws://127.0.0.1:4567');
  });

  it('emits dismissed when Dismiss button is clicked', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const fixture = TestBed.createComponent(StartTabComponent);
    let count = 0;
    fixture.componentInstance.dismissed.subscribe(() => {
      count += 1;
    });
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    (fixture.nativeElement.querySelector('[data-testid="start-dismiss-btn"]') as HTMLButtonElement).click();
    expect(count).toBe(1);
  });
});
