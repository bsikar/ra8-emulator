import { ChangeDetectionStrategy, Component, DestroyRef, computed, effect, inject, signal } from '@angular/core';
import { takeUntilDestroyed } from '@angular/core/rxjs-interop';
import { ActivatedRoute } from '@angular/router';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import type { StoredCustomBoardPreset } from '../core/stores/board-composer.types';
import { BoardStore } from '../core/stores/board.store';
import { HardwareHilStore } from '../core/stores/hardware-hil.store';
import { PreferencesStore, type WorkbenchLayoutMode } from '../core/stores/preferences.store';
import { HardwareHilFaultsComponent } from '../features/hardware/hardware-hil-faults.component';
import { HardwareMmioComponent } from '../features/hardware/hardware-mmio.component';
import { HardwarePanelIoComponent } from '../features/hardware/hardware-panel-io.component';
import { BoardComposerModalComponent } from '../features/workspace/board-composer-modal.component';
import { SplitPaneComponent } from '../shared/ui/split-pane.component';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';

@Component({
  selector: 'app-hardware-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [
    SplitPaneComponent,
    TonalButtonComponent,
    HardwarePanelIoComponent,
    HardwareHilFaultsComponent,
    HardwareMmioComponent,
    BoardComposerModalComponent,
  ],
  template: `
    <div class="hw-shell">
      <div class="hw-toolbar">
        <div class="layout-switcher" data-testid="hardware-layout-switcher">
          <button type="button" class="sw-tab" title="Interactive panel &amp; fitted parts" [class.is-active]="layout() === 'board'" (click)="setLayout('board')">Board</button>
          <button type="button" class="sw-tab" title="Fault injector &amp; MMIO registers" [class.is-active]="layout() === 'debugger'" (click)="setLayout('debugger')">Debugger</button>
          <button type="button" class="sw-tab" title="3-column split view" [class.is-active]="layout() === 'split'" (click)="setLayout('split')">Split</button>
        </div>
        <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
          <span class="es-meta mono">{{ statusSummary() }}</span>
          <app-tonal-button testId="hardware-customize-board-btn" (pressed)="composerOpen.set(true)">
            Customize Board
          </app-tonal-button>
        </div>
      </div>

      <div class="hw-body">
        @if (layout() === 'board') {
          <app-split-pane primarySize="52%" persistKey="hardware-board-split" [minPrimaryPx]="320" [minSecondaryPx]="300">
            <app-hardware-panel-io pane-primary />
            <app-hardware-hil-faults pane-secondary />
          </app-split-pane>
        } @else if (layout() === 'debugger') {
          <app-split-pane primarySize="46%" persistKey="hardware-debug-split" [minPrimaryPx]="300" [minSecondaryPx]="320">
            <app-hardware-hil-faults pane-primary />
            <app-hardware-mmio pane-secondary />
          </app-split-pane>
        } @else {
          <app-split-pane primarySize="34%" persistKey="hardware-col1-split" [minPrimaryPx]="310" [minSecondaryPx]="600">
            <app-hardware-panel-io pane-primary />
            <app-split-pane pane-secondary primarySize="49%" persistKey="hardware-col2-split" [minPrimaryPx]="290" [minSecondaryPx]="300">
              <app-hardware-hil-faults pane-primary />
              <app-hardware-mmio pane-secondary />
            </app-split-pane>
          </app-split-pane>
        }
      </div>
      <app-board-composer-modal
        [open]="composerOpen()"
        [seedPreset]="board.selectedPreset()"
        (closed)="composerOpen.set(false)"
        (saved)="onBoardSaved($event)"
        (removed)="onBoardRemoved($event)"
      />
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .hw-shell { display: flex; flex-direction: column; height: 100%; min-width: 0; background: var(--es-canvas); }
      .hw-toolbar { display: flex; align-items: center; justify-content: space-between; gap: 10px; padding: 6px 12px; border-bottom: 1px solid var(--es-border); background: var(--es-chrome); flex-wrap: wrap; }
      .layout-switcher { display: inline-flex; border: 1px solid var(--es-border); border-radius: var(--es-radius); overflow: hidden; background: var(--es-container); }
      .sw-tab { border: 0; background: transparent; color: var(--es-text-muted); font-size: 12px; padding: 3px 10px; cursor: pointer; }
      .sw-tab.is-active { background: var(--es-interactive); color: var(--es-text-primary); }
      .hw-body { flex: 1; min-height: 0; min-width: 0; }
    `,
  ],
})
export class HardwareRouteComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly board = inject(BoardStore);
  private readonly hil = inject(HardwareHilStore);
  private readonly prefs = inject(PreferencesStore);
  private readonly route = inject(ActivatedRoute, { optional: true });

  protected readonly composerOpen = signal<boolean>(false);

  protected readonly layout = signal<WorkbenchLayoutMode>(this.loadHardwareLayout());

  protected readonly statusSummary = computed(() => {
    const target = this.board.selectedPreset()?.targetId.toUpperCase() || this.board.boardProfileName().toUpperCase();
    const faults = this.hil.fittedParts().filter((p) => p.activeFault !== null).length;
    if (!this.rpc.isConnected()) return `${target} · Offline — connect a session to inspect board hardware.`;
    return `${target} · ${faults} active HIL fault(s) · ${this.hil.periphBlocks().length} MMIO blocks`;
  });

  constructor() {
    this.route?.queryParamMap.pipe(takeUntilDestroyed(inject(DestroyRef))).subscribe((params) => {
      if (params.get('compose') === '1') this.composerOpen.set(true);
    });
    effect(() => {
      if (this.rpc.isConnected() && this.rpc.sessionLoaded()) void this.hil.refreshPartsAndPeripherals();
    });
  }

  protected onBoardSaved(preset: StoredCustomBoardPreset): void {
    this.board.upsertCustomBoard(preset);
    this.composerOpen.set(false);
  }

  protected onBoardRemoved(id: string): void {
    this.board.removeCustomBoard(id);
    this.composerOpen.set(false);
  }

  protected setLayout(mode: WorkbenchLayoutMode): void {
    this.layout.set(mode);
    try { localStorage.setItem('ra8.hardwareLayout.v1', mode); } catch (err) { void err; }
  }

  private loadHardwareLayout(): WorkbenchLayoutMode {
    try {
      const raw = localStorage.getItem('ra8.hardwareLayout.v1');
      if (raw === 'board' || raw === 'debugger' || raw === 'split') return raw;
    } catch (err) { void err; }
    return this.prefs.prefs().workbenchLayout;
  }
}
