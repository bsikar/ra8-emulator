import { ChangeDetectionStrategy, Component, inject } from '@angular/core';
import { WebAudioService } from '../../core/audio/web-audio.service';

@Component({
  selector: 'app-audio-player-bar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="audio-bar" data-testid="audio-player-bar">
      <div class="audio-row">
        <button
          type="button"
          class="mini-btn"
          [class.is-active]="audio.enabled()"
          data-testid="audio-toggle-btn"
          (click)="audio.toggle()"
        >
          {{ audio.enabled() ? 'Stop Audio' : 'Enable Audio' }}
        </button>
        <button
          type="button"
          class="mini-btn"
          data-testid="audio-mute-btn"
          [disabled]="!audio.enabled()"
          (click)="audio.setMuted(!audio.muted())"
        >
          {{ audio.muted() ? 'Unmute' : 'Mute' }}
        </button>
        <label class="vol-wrap">
          <span class="es-meta">Vol</span>
          <input
            type="range"
            min="0"
            max="1"
            step="0.05"
            class="vol-slider"
            aria-label="Audio output volume"
            data-testid="audio-volume-slider"
            [value]="audio.volume()"
            (input)="onVolumeInput($event)"
          />
        </label>
        <span class="es-kbd mono" data-testid="audio-source-badge">{{ audio.sourceBadge() }}</span>
      </div>
      <div class="audio-meta mono" data-testid="audio-telemetry">
        <span>{{ audio.sampleRate() }} Hz</span>
        <span>buf {{ audio.bufferedSamples() }}</span>
        <span>drop {{ audio.droppedSamples() }}</span>
        <span>underrun {{ audio.underruns() }}</span>
      </div>
      @if (audio.error()) {
        <p class="audio-err" data-testid="audio-error">{{ audio.error() }}</p>
      }
    </div>
  `,
  styles: [
    `
      .audio-bar { display: flex; flex-direction: column; gap: 6px; }
      .audio-row { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; }
      .mini-btn {
        border: 1px solid var(--es-border); background: transparent;
        color: var(--es-text-secondary); border-radius: var(--es-radius-sm);
        font-size: 12px; padding: 2px 8px; cursor: pointer;
      }
      .mini-btn.is-active { background: var(--es-interactive); color: var(--es-text-primary); }
      .mini-btn:disabled { opacity: 0.45; cursor: not-allowed; }
      .vol-wrap { display: inline-flex; align-items: center; gap: 4px; }
      .vol-slider { width: 84px; accent-color: var(--es-signal-cursor); }
      .audio-meta { display: flex; gap: 10px; font-size: 12px; color: var(--es-text-muted); flex-wrap: wrap; }
      .audio-err { margin: 0; font-size: 12px; color: var(--es-signal-fault); }
    `,
  ],
})
export class AudioPlayerBarComponent {
  protected readonly audio = inject(WebAudioService);

  protected onVolumeInput(event: Event): void {
    const val = Number.parseFloat((event.target as HTMLInputElement).value);
    if (Number.isFinite(val)) this.audio.setVolume(val);
  }
}
