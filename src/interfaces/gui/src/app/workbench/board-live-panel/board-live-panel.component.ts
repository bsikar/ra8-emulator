import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  OnDestroy,
  computed,
  effect,
  inject,
  input,
  signal,
  untracked,
  viewChild,
} from '@angular/core';
import { Core, InputKind, Topic } from 'ra8-rpc-client';
import { Subscription } from 'rxjs';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { WasmSessionService } from '../../core/wasm/wasm-session.service';
import { BoardStore } from '../../core/stores/board.store';
import { ExecutionStore } from '../../core/stores/execution.store';
import {
  type PanelCrosshair,
  exportRgbaToPngDataUrl,
  paintHiDpiPanelCanvas,
} from '../../features/hardware/hardware-panel-helpers';
import {
  type AdaptiveLcdMode,
  computeAdaptiveLcdPolicy,
  createLcdScrubberState,
  pushDirtyRectAdaptive,
  pushRgbaFrameAdaptive,
  selectAdaptiveModeForSpeed,
  speedMilliForAdaptiveMode,
} from '../../features/hardware/lcd-scrubber-model';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { formatVirtualTime } from '../../shared/utils/hex';
import { mapClientPointToPanel, observeHiDpiCanvas } from '../../shared/utils/hidpi-canvas';

type TouchGestureMode = 'tap' | 'swipe' | 'long_press';

@Component({
  selector: 'app-board-live-panel',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  templateUrl: './board-live-panel.component.html',
  styleUrl: './board-live-panel.component.css',
})
export class BoardLivePanelComponent implements OnDestroy {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly board = inject(BoardStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly wasmSession = inject(WasmSessionService);

  public readonly compact = input<boolean>(false);

  private readonly lcdCanvas = viewChild<ElementRef<HTMLCanvasElement>>('lcdCanvas');
  private readonly subs = new Subscription();
  private attachedCanvas: HTMLCanvasElement | null = null;
  private stopObserver: (() => void) | null = null;
  private dragStart: { x: number; y: number; tsMs: number } | null = null;
  private lastSyncedSpeedMilli = this.execution.speedMilli();
  private rafId: number | null = null;
  private paintCounter = 0;

  protected readonly scrubState = signal(createLcdScrubberState(480, 272));
  protected readonly liveMode = signal<boolean>(true);
  protected readonly selectedIndex = signal<number>(0);
  protected readonly adaptiveMode = signal<AdaptiveLcdMode>('rate_1x');
  protected readonly touchMode = signal<TouchGestureMode>('tap');
  protected readonly crosshair = signal<PanelCrosshair | null>(null);

  protected readonly frames = computed(() => this.scrubState().frames);
  protected readonly maxFrameIndex = computed(() => Math.max(0, this.frames().length - 1));
  protected readonly effectiveFrameIndex = computed(() =>
    this.liveMode() ? this.maxFrameIndex() : Math.min(this.selectedIndex(), this.maxFrameIndex())
  );

  protected readonly hasPanel = computed(() => {
    const parts = this.board.boardParts();
    if (parts) return parts.panelWidth > 0 && parts.panelHeight > 0;
    const profile = this.board.boardProfile();
    return profile !== null && profile.panel !== null;
  });

  protected readonly panelDimensions = computed(() => {
    const parts = this.board.boardParts();
    if (parts && parts.panelWidth > 0 && parts.panelHeight > 0) {
      return { w: parts.panelWidth, h: parts.panelHeight };
    }
    if (this.compact()) return { w: 800, h: 480 };
    const st = this.scrubState();
    return { w: st.width, h: st.height };
  });

  protected readonly panelAspectRatio = computed(() => {
    const { w, h } = this.panelDimensions();
    return `${w} / ${h}`;
  });

  protected readonly panelResolution = computed(() => {
    const { w, h } = this.panelDimensions();
    return `${w}x${h}`;
  });

  protected readonly panelDimsLabel = computed(() => {
    const { w, h } = this.panelDimensions();
    return `${w}×${h} · RGB565`;
  });

  protected readonly boardHeader = computed(() => {
    const name = this.compact()
      ? this.board.selectedPreset()?.partNumber || this.board.boardProfileName()
      : this.board.selectedPreset()?.targetId.toUpperCase() || this.board.boardProfileName().toUpperCase();
    return this.board.lcdFrames() > 0 ? `${name} · ${this.board.lcdFps()} FPS` : name;
  });

  protected readonly crosshairLabel = computed(() => {
    const pt = this.crosshair();
    return pt ? `x: ${pt.x}  y: ${pt.y}` : 'x: —  y: —';
  });

  protected readonly showLcdIdleOverlay = computed(
    () => this.hasPanel() && this.board.lcdFrames() === 0 && this.scrubState().capturedCount === 0
  );
  protected readonly lcdIdleText = computed(() => {
    if (!this.rpc.isConnected() || !this.rpc.sessionLoaded()) {
      return 'Display idle — load firmware to render GLCDC frames.';
    }
    if (this.execution.isRunning()) {
      return 'No GLCDC frames yet — firmware may be headless or driving SPI e-paper.';
    }
    return 'No GLCDC frames yet — run firmware to start display output.';
  });

  protected readonly ledPreview = computed(() => this.board.ledStates().slice(0, this.compact() ? 4 : 6));

  protected readonly scrubberStatus = computed(() => {
    const list = this.frames();
    if (list.length === 0) return '0 / 120';
    const idx = this.effectiveFrameIndex();
    const frame = list[idx];
    return frame ? `#${idx + 1}/${list.length} · ${formatVirtualTime(frame.virtualNs)}` : '0 / 120';
  });

  constructor() {
    effect(() => {
      const canvas = this.lcdCanvas()?.nativeElement ?? null;
      if (canvas === this.attachedCanvas) return;
      this.stopObserver?.();
      this.stopObserver = null;
      this.attachedCanvas = canvas;
      if (!canvas) return;
      const { w, h } = untracked(() => this.panelDimensions());
      this.board.attachCanvas(canvas, w, h);
      this.stopObserver = observeHiDpiCanvas(canvas, () => {
        if (!untracked(() => this.compact())) this.repaintCanvas();
      });
    });

    this.subs.add(
      this.rpc.lcdDirty$.subscribe((rect) => {
        if (this.compact()) return;
        const policy = computeAdaptiveLcdPolicy(this.adaptiveMode());
        const frameNs = rect.virtualNs > 0n ? rect.virtualNs : this.execution.virtualTimeNs();
        this.scrubState.update((st) => pushDirtyRectAdaptive(st, rect, frameNs, policy, Date.now()));
      })
    );
    this.subs.add(
      this.wasmSession.wasmFrame$.subscribe((frame) => {
        if (this.compact()) return;
        const policy = computeAdaptiveLcdPolicy(this.adaptiveMode());
        this.scrubState.update((st) =>
          pushRgbaFrameAdaptive(
            st, frame.width, frame.height, frame.rgba, this.execution.virtualTimeNs(), policy, Date.now()
          )
        );
      })
    );

    effect(() => {
      if (this.compact()) return;
      this.scrubState();
      this.liveMode();
      this.selectedIndex();
      this.crosshair();
      this.scheduleRepaint();
    });

    effect(() => {
      const cur = this.execution.speedMilli();
      if (this.compact() || cur === this.lastSyncedSpeedMilli) return;
      this.lastSyncedSpeedMilli = cur;
      const next = selectAdaptiveModeForSpeed(cur);
      this.adaptiveMode.set(next);
      void this.applySubscribeRate(next);
    });
  }

  public ngOnDestroy(): void {
    if (this.rafId !== null && typeof cancelAnimationFrame === 'function') {
      cancelAnimationFrame(this.rafId);
      this.rafId = null;
    }
    this.stopObserver?.();
    this.stopObserver = null;
    this.attachedCanvas = null;
    this.subs.unsubscribe();
  }

  protected ledName(index: number): string {
    return this.board.boardParts()?.ledNames[index] ?? `LED${index + 1}`;
  }

  protected onCameraChange(event: Event): void {
    const value = (event.target as HTMLSelectElement).value;
    void this.board.setCamera(value);
  }

  protected onScrubInput(event: Event): void {
    const idx = Number.parseInt((event.target as HTMLInputElement).value, 10);
    this.liveMode.set(false);
    this.selectedIndex.set(Number.isFinite(idx) ? idx : 0);
  }

  protected resumeLive(): void {
    this.liveMode.set(true);
    void this.applySubscribeRate(this.adaptiveMode());
  }

  protected onRateChange(event: Event): void {
    if (this.rpc.observeOnly()) return;
    const val = (event.target as HTMLSelectElement).value as AdaptiveLcdMode;
    if (val === 'slow_0_1x' || val === 'rate_1x' || val === 'rate_100x' || val === 'rate_max') {
      const targetMilli = speedMilliForAdaptiveMode(val);
      this.lastSyncedSpeedMilli = targetMilli;
      this.adaptiveMode.set(val);
      void this.applySubscribeRate(val);
      if (typeof this.rpc.activeClient?.setSpeed === 'function') {
        void this.execution.setSpeed(targetMilli);
      }
    }
  }

  protected onTouchModeChange(event: Event): void {
    const val = (event.target as HTMLSelectElement).value;
    if (val === 'tap' || val === 'swipe' || val === 'long_press') this.touchMode.set(val);
  }

  protected savePng(): void {
    if (this.frames().length === 0 && this.board.lcdFrames() === 0) return;
    const frame = this.activeFrameRgba();
    const url = exportRgbaToPngDataUrl(frame.rgba, frame.width, frame.height);
    if (!url) {
      this.rpc.pushToast('PNG export requires a browser canvas context', 'neutral');
      return;
    }
    const link = document.createElement('a');
    link.href = url;
    link.download = 'ra8-panel.png';
    link.click();
    this.rpc.pushToast('Saved panel frame PNG');
  }

  protected onCanvasPointerMove(event: PointerEvent): void {
    if (this.compact()) return;
    const hit = this.mapPointer(event);
    if (hit) this.crosshair.set(hit);
  }

  protected onCanvasPointerLeave(): void {
    if (this.compact()) return;
    this.crosshair.set(null);
  }

  protected onCanvasPointerDown(event: PointerEvent): void {
    if (this.compact()) return;
    const hit = this.mapPointer(event);
    if (hit) {
      this.crosshair.set(hit);
      this.dragStart = { x: hit.x, y: hit.y, tsMs: Date.now() };
    }
  }

  protected onCanvasPointerUp(event: PointerEvent): void {
    if (this.compact()) return;
    const start = this.dragStart;
    this.dragStart = null;
    if (!start || !this.rpc.isConnected() || this.rpc.observeOnly()) return;
    const end = this.mapPointer(event) ?? { x: start.x, y: start.y };
    const dist = Math.hypot(end.x - start.x, end.y - start.y);
    const elapsedMs = Date.now() - start.tsMs;
    if (this.touchMode() === 'swipe' || dist >= 12) {
      void this.board.sendTouch(InputKind.Swipe, start.x, start.y, end.x, end.y, 120_000_000n);
    } else if (this.touchMode() === 'long_press' || elapsedMs >= 500) {
      void this.board.sendTouch(InputKind.LongPress, start.x, start.y, start.x, start.y, 600_000_000n);
    } else {
      void this.board.sendTouch(InputKind.Tap, start.x, start.y);
    }
  }

  private activeFrameRgba(): { rgba: Uint8ClampedArray; width: number; height: number } {
    const st = this.scrubState();
    const snap = !this.liveMode() ? st.frames[this.effectiveFrameIndex()] : undefined;
    if (snap) return { rgba: snap.rgba, width: snap.width, height: snap.height };
    const dims = st.capturedCount === 0 ? this.panelDimensions() : { w: st.width, h: st.height };
    return { rgba: st.backingRgba, width: dims.w, height: dims.h };
  }

  private scheduleRepaint(): void {
    const isJsdom = typeof navigator !== 'undefined' && /jsdom/i.test(navigator.userAgent);
    if (typeof requestAnimationFrame !== 'function' || isJsdom) {
      this.repaintCanvas();
      return;
    }
    if (this.rafId !== null) return;
    this.rafId = requestAnimationFrame(() => {
      this.rafId = null;
      this.repaintCanvas();
    });
  }

  private repaintCanvas(): void {
    const canvas = this.lcdCanvas()?.nativeElement;
    if (!canvas) return;
    const frame = this.activeFrameRgba();
    paintHiDpiPanelCanvas(canvas, frame.rgba, frame.width, frame.height, this.crosshair());
    canvas.dataset['paintCount'] = String(++this.paintCounter);
  }

  private mapPointer(event: PointerEvent): PanelCrosshair | null {
    const canvas = this.lcdCanvas()?.nativeElement;
    if (!canvas) return null;
    const { width, height } = this.activeFrameRgba();
    const hit = mapClientPointToPanel(event.clientX, event.clientY, canvas.getBoundingClientRect(), width, height, true);
    return hit.inside ? { x: hit.x, y: hit.y } : null;
  }

  private async applySubscribeRate(mode: AdaptiveLcdMode): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client) return;
    const policy = computeAdaptiveLcdPolicy(mode);
    try {
      await client.subscribe(Core.Cpu0, Topic.LcdDirty, policy.subscribeRateHz);
    } catch (err) {
      this.rpc.noteOptionalError(err);
    }
  }
}
