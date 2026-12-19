import {
  ChangeDetectionStrategy,
  Component,
  type ElementRef,
  computed,
  effect,
  inject,
  signal,
  viewChild,
} from '@angular/core';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { LogicAnalyzerStore } from '../../core/stores/logic-analyzer.store';
import {
  formatLogicTimeNs,
  renderLogicWaveformCanvas,
  xToLogicTimeNs,
} from './logic-waveform-render';

@Component({
  selector: 'app-logic-analyzer-pane',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="la-shell" data-testid="logic-analyzer-pane">
      <div class="la-toolbar">
        <div class="la-group">
          <span class="la-title">Logic Analyzer</span>
          <span class="es-kbd mono" [class.is-demo]="store.isDemo()" data-testid="la-source-badge">{{ store.sourceLabel() }}</span>
          <span class="es-meta mono" data-testid="la-cursor-readout">
            Cursor: {{ cursorText() }}
          </span>
          <span class="es-meta mono" data-testid="la-window-readout">
            Window: {{ windowText() }}
          </span>
        </div>

        <div class="la-group">
          <button
            type="button" class="la-btn" data-testid="la-refresh-btn"
            [disabled]="!rpc.isConnected() || store.loading()"
            (click)="store.refreshFromRpc()" >
            {{ store.loading() ? 'Capturing…' : 'Capture' }}
          </button>
          <button type="button" class="la-btn" data-testid="la-demo-btn" (click)="store.loadSampleCapture()">
            Load Demo
          </button>
          <button type="button" class="la-btn" data-testid="la-zoom-in-btn" (click)="store.zoom(0.5)">+</button>
          <button type="button" class="la-btn" data-testid="la-zoom-out-btn" (click)="store.zoom(2)">−</button>
          <button type="button" class="la-btn" data-testid="la-fit-btn" (click)="store.fitAll()">Fit</button>
          <label class="la-toggle">
            <input
              type="checkbox"
              data-testid="la-sync-checkbox"
              [checked]="store.syncToTimeTravel()"
              (change)="onSyncToggle($event)"
            />
            <span>Sync Rewind</span>
          </label>
        </div>
      </div>

      @if (store.errorMessage(); as errMsg) {
        <div class="la-error" role="alert" data-testid="la-error-banner">
          <span>{{ errMsg }}</span>
          <button type="button" class="la-btn" (click)="store.errorMessage.set(null)">Dismiss</button>
        </div>
      }

      @if (store.snapshot(); as snap) {
        <div class="la-canvas-wrap">
          <canvas
            #waveCanvas
            class="la-canvas"
            data-testid="logic-waveform-canvas"
            (wheel)="onWheel($event)"
            (pointerdown)="onPointerDown($event)"
            (pointermove)="onPointerMove($event)"
            (pointerup)="onPointerUp($event)"
          ></canvas>
        </div>
        <div class="la-footer" data-testid="la-decoded-strip">
          <span class="es-meta mono">
            {{ snap.channels.length }} ch · {{ snap.transitions.length }} edges ·
            {{ store.decodedSpans().length }} decoded frames
          </span>
          <div class="la-chips">
            @for (sp of decodedPreview(); track $index) {
              <span class="la-chip mono" [class.is-err]="!sp.ok" [attr.title]="sp.detail">
                {{ sp.protocol.toUpperCase() }} {{ sp.label }}
              </span>
            }
          </div>
        </div>
      } @else {
        <div class="la-empty" data-testid="la-empty-state">
          <p class="es-meta">
            No logic capture loaded. Click <strong>Capture</strong> on a connected lab
            session or <strong>Load Demo</strong> to inspect sample UART/SPI/I2C waveforms.
          </p>
        </div>
      }
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .la-shell {
        display: flex; flex-direction: column; height: 100%;
        background: var(--es-canvas); color: var(--es-text-primary);
      }
      .la-toolbar {
        display: flex; align-items: center; justify-content: space-between; gap: 8px;
        padding: 5px 10px; border-bottom: 1px solid var(--es-border);
        background: var(--es-chrome); flex-wrap: wrap;
      }
      .la-group { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
      .la-title { font-size: 12px; font-weight: 600; }
      .la-btn {
        border: 1px solid var(--es-border); background: var(--es-container);
        color: var(--es-text-secondary); border-radius: var(--es-radius-sm);
        font-size: 12px; padding: 2px 8px; cursor: pointer;
      }
      .la-btn:hover:not(:disabled) { background: var(--es-interactive); color: var(--es-text-primary); }
      .la-btn:disabled { opacity: 0.45; cursor: not-allowed; }
      .la-toggle {
        display: inline-flex; align-items: center; gap: 4px;
        font-size: 12px; color: var(--es-text-secondary);
      }
      .la-canvas-wrap { flex: 1; min-height: 120px; overflow: auto; position: relative; }
      .la-canvas { display: block; width: 100%; cursor: crosshair; }
      .la-footer {
        display: flex; align-items: center; justify-content: space-between; gap: 8px;
        padding: 4px 10px; border-top: 1px solid var(--es-border);
        background: var(--es-chrome); overflow-x: auto;
      }
      .la-chips { display: inline-flex; gap: 5px; flex-wrap: nowrap; }
      .la-chip {
        font-size: 12px; padding: 1px 6px; border-radius: 3px;
        background: var(--es-container); border: 1px solid var(--es-border);
        white-space: nowrap;
      }
      .la-chip.is-err { border-color: var(--es-signal-fault); color: var(--es-signal-fault); }
      .la-error {
        display: flex; align-items: center; justify-content: space-between; gap: 10px;
        padding: 6px 10px; font-size: 12px; color: var(--es-signal-fault);
        border-bottom: 1px solid var(--es-signal-fault); background: var(--es-container);
      }
      .es-kbd.is-demo { border-color: var(--es-signal-cursor); color: var(--es-signal-cursor); }
      .la-empty { flex: 1; display: grid; place-items: center; padding: 16px; text-align: center; }
    `,
  ],
})
export class LogicAnalyzerPaneComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly store = inject(LogicAnalyzerStore);
  private readonly waveCanvas = viewChild<ElementRef<HTMLCanvasElement>>('waveCanvas');

  private readonly dragging = signal<boolean>(false);
  private dragStartX = 0;
  private dragStartViewNs = 0;
  private dragMoved = false;

  protected readonly cursorText = computed(() => formatLogicTimeNs(this.store.cursorNs()));
  protected readonly windowText = computed(
    () => `${formatLogicTimeNs(this.store.viewStartNs())} .. ${formatLogicTimeNs(this.store.viewEndNs())}`
  );
  protected readonly decodedPreview = computed(() => this.store.decodedSpans().slice(0, 12));

  constructor() {
    effect(() => {
      const snap = this.store.snapshot();
      const canvas = this.waveCanvas()?.nativeElement;
      const decoded = this.store.decodedSpans();
      const startNs = this.store.viewStartNs();
      const endNs = this.store.viewEndNs();
      const cursorNs = this.store.cursorNs();
      if (snap && canvas) {
        renderLogicWaveformCanvas(canvas, snap, decoded, { startNs, endNs, cursorNs });
      }
    });
  }

  protected onSyncToggle(event: Event): void {
    this.store.syncToTimeTravel.set((event.target as HTMLInputElement).checked);
  }

  protected onWheel(event: WheelEvent): void {
    const canvas = this.waveCanvas()?.nativeElement;
    if (!canvas) return;
    event.preventDefault();
    const rect = canvas.getBoundingClientRect();
    const anchorNs = xToLogicTimeNs(event.clientX - rect.left, rect.width, {
      startNs: this.store.viewStartNs(),
      endNs: this.store.viewEndNs(),
      cursorNs: this.store.cursorNs(),
    });
    this.store.zoom(event.deltaY > 0 ? 1.35 : 0.72, anchorNs);
  }

  protected onPointerDown(event: PointerEvent): void {
    if (event.button !== 0) return;
    this.dragging.set(true);
    this.dragMoved = false;
    this.dragStartX = event.clientX;
    this.dragStartViewNs = this.store.viewStartNs();
  }

  protected onPointerMove(event: PointerEvent): void {
    if (!this.dragging()) return;
    const canvas = this.waveCanvas()?.nativeElement;
    if (!canvas) return;
    const dx = event.clientX - this.dragStartX;
    if (Math.abs(dx) < 4) return;
    this.dragMoved = true;
    const span = Math.max(20, this.store.viewEndNs() - this.store.viewStartNs());
    const plotW = Math.max(1, canvas.clientWidth - 124);
    const deltaNs = (-dx / plotW) * span;
    const nextStart = Math.max(0, this.dragStartViewNs + deltaNs);
    this.store.viewStartNs.set(Math.round(nextStart));
    this.store.viewEndNs.set(Math.round(nextStart + span));
  }

  protected onPointerUp(event: PointerEvent): void {
    const wasMoved = this.dragMoved;
    this.dragging.set(false);
    this.dragMoved = false;
    if (wasMoved) return;
    const canvas = this.waveCanvas()?.nativeElement;
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const tsNs = xToLogicTimeNs(event.clientX - rect.left, rect.width, {
      startNs: this.store.viewStartNs(),
      endNs: this.store.viewEndNs(),
      cursorNs: this.store.cursorNs(),
    });
    this.store.scrubTo(tsNs);
  }
}
