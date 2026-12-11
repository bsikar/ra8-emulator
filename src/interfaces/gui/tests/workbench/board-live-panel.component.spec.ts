import { ChangeDetectionStrategy, Component, signal } from '@angular/core';
import { TestBed } from '@angular/core/testing';
import { findBoardPreset } from 'ra8-rpc-client';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { BoardStore } from '../../src/app/core/stores/board.store';
import { BoardLivePanelComponent } from '../../src/app/workbench/board-live-panel/board-live-panel.component';

@Component({
  standalone: true,
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [BoardLivePanelComponent],
  template: `<app-board-live-panel [compact]="compact()" />`,
})
class TestHostComponent {
  public readonly compact = signal<boolean>(true);
}

describe('BoardLivePanelComponent', () => {
  beforeEach(() => {
    TestBed.configureTestingModule({});
  });

  it('attaches canvas once per mounted instance, never detaches on destroy, and toggles compact vs full controls', () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);

    const attachSpy = vi.spyOn(board, 'attachCanvas');
    const detachSpy = vi.spyOn(board, 'detachCanvas');

    const panelPreset = findBoardPreset('ra8d2')!;
    board.selectedPreset.set(panelPreset);
    board.boardProfile.set(panelPreset.profile);
    rpc.connectionState.set('connected');

    const fixture = TestBed.createComponent(TestHostComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;

    expect(attachSpy).toHaveBeenCalledTimes(1);
    expect(el.textContent).toContain('BOARD PREVIEW');
    expect(el.querySelector('[data-testid="board-live-canvas"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="hardware-touch-mode"]')).toBeNull();
    expect(el.querySelector('[data-testid="hardware-frame-scrubber"]')).toBeNull();

    // Switching compact -> false keeps the same mounted canvas without re-attaching
    fixture.componentInstance.compact.set(false);
    fixture.detectChanges();
    expect(attachSpy).toHaveBeenCalledTimes(1);
    expect(el.textContent).toContain('INTERACTIVE PANEL');
    expect(el.querySelector('[data-testid="hardware-lcd-canvas"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="hardware-touch-mode"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="hardware-lcd-rate"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="hardware-save-png-btn"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="hardware-frame-scrubber"]')).not.toBeNull();

    // Destroying must not detach the shared canvas
    fixture.destroy();
    expect(detachSpy).not.toHaveBeenCalled();
  });

  it('shows headless card for headless boards and dispatches SW1/SW2 presses', async () => {
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const sendButtonSpy = vi.spyOn(board, 'sendButton').mockResolvedValue(true);

    rpc.connectionState.set('connected');
    const headless = findBoardPreset('fpb-ra8e1')!;
    board.selectedPreset.set(headless);
    board.boardProfile.set(headless.profile);

    const fixture = TestBed.createComponent(TestHostComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;

    expect(el.querySelector('[data-testid="board-live-headless-card"]')).not.toBeNull();
    expect(el.textContent).toContain('Headless target profile');

    const sw1 = el.querySelector('[data-testid="board-live-sw-0"]') as HTMLButtonElement;
    const sw2 = el.querySelector('[data-testid="board-live-sw-1"]') as HTMLButtonElement;
    sw1.click();
    sw2.click();
    expect(sendButtonSpy).toHaveBeenNthCalledWith(1, 0);
    expect(sendButtonSpy).toHaveBeenNthCalledWith(2, 1);
  });
});
