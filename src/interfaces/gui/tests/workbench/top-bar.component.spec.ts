import { TestBed } from '@angular/core/testing';
import { provideRouter } from '@angular/router';
import { CAP_BUILD, Core } from 'ra8-rpc-client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { appRoutes } from '../../src/app/app.routes';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { BoardStore } from '../../src/app/core/stores/board.store';
import { DebugStore } from '../../src/app/core/stores/debug.store';
import { ExecutionStore } from '../../src/app/core/stores/execution.store';
import { CommandModeStore } from '../../src/app/shell/command-mode.store';
import { TopBarComponent } from '../../src/app/workbench/top-bar/top-bar.component';
import { WorkbenchLayoutStore } from '../../src/app/workbench/workbench-layout.store';

describe('TopBarComponent', () => {
  beforeEach(() => {
    localStorage.clear();
  });

  afterEach(() => {
    localStorage.clear();
  });

  it('opens connection popover without an ELF and run config popover when an ELF is loaded', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const board = TestBed.inject(BoardStore);

    const fixture = TestBed.createComponent(TopBarComponent);
    let popoverToggles = 0;
    fixture.componentInstance.toggleConnectionPopover.subscribe(() => {
      popoverToggles += 1;
    });
    fixture.autoDetectChanges(true);
    await fixture.whenStable();

    const el: HTMLElement = fixture.nativeElement;
    const chip = el.querySelector('[data-testid="topbar-target-chip"]') as HTMLButtonElement;
    expect(chip.textContent).toContain('No ELF');
    chip.click();
    expect(popoverToggles).toBe(1);
    expect(el.querySelector('[data-testid="topbar-run-config-popover"]')).toBeNull();

    board.cpu0ElfName.set('firmware.elf');
    await fixture.whenStable();
    expect(chip.textContent).toContain('firmware.elf');
    chip.click();
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="topbar-run-config-popover"]')).not.toBeNull();

    (el.querySelector('[data-testid="run-config-connection"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(popoverToggles).toBe(2);
  });

  it('shows Build button when CAP_BUILD is present and connected', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const fixture = TestBed.createComponent(TopBarComponent);
    fixture.autoDetectChanges(true);
    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="topbar-build-btn"]')).toBeNull();

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_BUILD);
    await fixture.whenStable();
    expect(el.querySelector('[data-testid="topbar-build-btn"]')).not.toBeNull();
  });

  it('binds execution buttons to ExecutionStore and panel toggles to WorkbenchLayoutStore', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const execution = TestBed.inject(ExecutionStore);
    const layout = TestBed.inject(WorkbenchLayoutStore);
    const cmdMode = TestBed.inject(CommandModeStore);

    const runSpy = vi.spyOn(execution, 'run').mockResolvedValue();
    const stepOverSpy = vi.spyOn(execution, 'stepOver').mockResolvedValue();
    const stepIntoSpy = vi.spyOn(execution, 'step').mockResolvedValue();
    const stepOutSpy = vi.spyOn(execution, 'stepOut').mockResolvedValue();
    const resetSpy = vi.spyOn(execution, 'resetImage').mockResolvedValue();
    const debug = TestBed.inject(DebugStore);

    const fixture = TestBed.createComponent(TopBarComponent);
    fixture.autoDetectChanges(true);
    await fixture.whenStable();
    const el: HTMLElement = fixture.nativeElement;

    const runBtn = el.querySelector('[data-testid="topbar-run-toggle"]') as HTMLButtonElement;
    const stepBtn = el.querySelector('[data-testid="topbar-step-over"]') as HTMLButtonElement;
    const stepIntoBtn = el.querySelector('[data-testid="debug-step-btn"]') as HTMLButtonElement;
    const stepOutBtn = el.querySelector('[data-testid="debug-step-out-btn"]') as HTMLButtonElement;
    const resetBtn = el.querySelector('[data-testid="topbar-reset"]') as HTMLButtonElement;
    expect(runBtn.disabled).toBe(true);
    expect(stepBtn.disabled).toBe(true);
    expect(stepIntoBtn.disabled).toBe(true);
    expect(stepOutBtn.disabled).toBe(true);
    expect(resetBtn.disabled).toBe(true);

    rpc.connectionState.set('connected');
    rpc.sessionLoaded.set(true);
    debug.activeCore.set(Core.Cpu1);
    await fixture.whenStable();
    expect(runBtn.disabled).toBe(false);
    expect(stepBtn.disabled).toBe(false);
    expect(stepIntoBtn.disabled).toBe(false);
    expect(stepOutBtn.disabled).toBe(false);
    expect(resetBtn.disabled).toBe(false);

    runBtn.click();
    stepBtn.click();
    stepIntoBtn.click();
    stepOutBtn.click();
    resetBtn.click();
    expect(runSpy).toHaveBeenCalledTimes(1);
    expect(stepOverSpy).toHaveBeenCalledWith(Core.Cpu1);
    expect(stepIntoSpy).toHaveBeenCalledWith(Core.Cpu1);
    expect(stepOutSpy).toHaveBeenCalledWith(Core.Cpu1);
    expect(resetSpy).toHaveBeenCalledTimes(1);

    rpc.setObserveOnly(true);
    await fixture.whenStable();
    expect(runBtn.disabled).toBe(true);

    const prevDrawer = layout.bottomDrawerOpen();
    (el.querySelector('[data-testid="toggle-drawer-btn"]') as HTMLButtonElement).click();
    expect(layout.bottomDrawerOpen()).toBe(!prevDrawer);

    (el.querySelector('[data-testid="command-palette-trigger"]') as HTMLButtonElement).click();
    expect(cmdMode.paletteOpen()).toBe(true);
  });
});
