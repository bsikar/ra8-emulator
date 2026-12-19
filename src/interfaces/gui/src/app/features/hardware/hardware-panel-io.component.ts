import { ChangeDetectionStrategy, Component, computed, effect, inject, signal } from '@angular/core';
import { Core, type RtcReport } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BoardStore } from '../../core/stores/board.store';
import { SdCardStore } from '../../core/stores/sd-card.store';
import { AudioPlayerBarComponent } from './audio-player-bar.component';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { BoardLivePanelComponent } from '../../workbench/board-live-panel/board-live-panel.component';
import {
  type CameraSourceKind,
  formatBoardMemorySummary,
  formatRtcReport,
  formatSiliconSummary,
  resolveCameraSpec,
} from './hardware-panel-helpers';

@Component({
  selector: 'app-hardware-panel-io',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, BoardLivePanelComponent, AudioPlayerBarComponent],
  templateUrl: './hardware-panel-io.component.html',
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; overflow: auto; }
      .panel-io { display: flex; flex-direction: column; min-width: 0; background: var(--es-canvas); }
      .sec { padding: 10px 12px; border-bottom: 1px solid var(--es-border); display: flex; flex-direction: column; gap: 8px; min-width: 0; }
      .sub-head, .cam-row, .sw-row, .kv-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
      .sub-head, .kv-row { justify-content: space-between; }
      .kv-row { font-size: 12px; color: var(--es-text-secondary); }
      .val-right { color: var(--es-text-primary); text-align: right; }
      .toggle-lbl { display: inline-flex; align-items: center; gap: 4px; font-size: 12px; color: var(--es-text-secondary); }
      .mini-btn { border: 1px solid var(--es-border); background: transparent; color: var(--es-text-secondary); border-radius: var(--es-radius-sm); font-size: 12px; padding: 2px 8px; cursor: pointer; }
      .mini-btn:disabled { opacity: 0.45; cursor: not-allowed; }
      .es-select { background: var(--es-chrome); color: var(--es-text-secondary); border: 1px solid var(--es-border); border-radius: var(--es-radius-sm); font-size: 12px; padding: 2px 6px; }
      .es-input { flex: 1; min-width: 100px; background: transparent; border: 0; border-bottom: 1px solid var(--es-border); color: var(--es-text-primary); font-size: 12px; padding: 3px 2px; }
    `,
  ],
})
export class HardwarePanelIoComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly board = inject(BoardStore);
  protected readonly sdCard = inject(SdCardStore);

  protected readonly cameraKind = signal<CameraSourceKind>('gradient');
  protected readonly cameraArg = signal<string>('');
  protected readonly allowWebcam = signal<boolean>(false);
  protected readonly rtcReport = signal<RtcReport | null>(null);

  protected readonly rtcText = computed(() => formatRtcReport(this.rtcReport()));
  protected readonly siliconSummary = computed(() => formatSiliconSummary(this.board.selectedPreset()));
  protected readonly memorySummary = computed(() => formatBoardMemorySummary(this.board.boardProfile()));

  constructor() {
    effect(() => {
      if (this.rpc.isConnected() && this.rpc.sessionLoaded()) {
        void this.refreshRtc();
      } else {
        this.rtcReport.set(null);
      }
    });
  }

  protected onCameraKindChange(event: Event): void {
    this.cameraKind.set((event.target as HTMLSelectElement).value as CameraSourceKind);
  }

  protected onCameraArgInput(event: Event): void {
    this.cameraArg.set((event.target as HTMLInputElement).value);
  }

  protected onWebcamConsentToggle(event: Event): void {
    this.allowWebcam.set((event.target as HTMLInputElement).checked);
  }

  protected applyCamera(event: Event): void {
    event.preventDefault();
    const spec = resolveCameraSpec(this.cameraKind(), this.cameraArg());
    void this.board.setCamera(spec, this.allowWebcam());
  }

  public async refreshRtc(): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client) return;
    try {
      this.rtcReport.set(await client.getRtc(Core.Cpu0));
    } catch (err) {
      this.rpc.noteOptionalError(err);
    }
  }
}
