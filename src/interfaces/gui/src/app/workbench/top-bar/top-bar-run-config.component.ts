import { ChangeDetectionStrategy, Component, computed, inject, output } from '@angular/core';
import { Router } from '@angular/router';
import { CAP_RECOVERY } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { ProfileStore } from '../../core/stores/profile.store';
import { RewindStore } from '../../core/stores/rewind.store';
import { TargetsStore, targetKeyFor } from '../../core/stores/targets.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';

@Component({
  selector: 'app-top-bar-run-config',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  host: {
    '(window:keydown.escape)': 'closePopover.emit()',
  },
  template: `
    <div
      class="rc-popover"
      role="dialog"
      aria-label="Target and run configuration"
      data-testid="topbar-run-config-popover"
      (click)="$event.stopPropagation()"
    >
      <div class="rc-section">
        <app-section-kicker label="RUN TARGET" />
        <button
          type="button"
          class="rc-item"
          [class.is-active]="targets.selectedKey() === 'local'"
          data-testid="run-config-target-local"
          (click)="targets.selectTarget('local')"
        >
          <span>Local Emulator</span>
          <span class="mono es-meta">{{ targets.selectedKey() === 'local' ? 'active' : 'select' }}</span>
        </button>
        @for (entry of targets.targets(); track keyOf(entry)) {
          <button
            type="button"
            class="rc-item"
            [class.is-active]="targets.selectedKey() === keyOf(entry)"
            (click)="targets.selectTarget(keyOf(entry))"
          >
            <span>{{ entry.target.vendor }} {{ entry.target.model }}</span>
            <span class="mono es-meta">{{ entry.target.connection }}</span>
          </button>
        }
      </div>

      <div class="rc-section">
        <app-section-kicker label="TELEMETRY & RECORDING" />
        <div class="rc-row">
          <span>Rewind Recording</span>
          <span class="mono es-meta" data-testid="run-config-recording-status">
            {{ rewindCapable() ? rewind.branches().length + ' branches' : 'unavailable' }}
          </span>
        </div>
        <button
          type="button"
          class="rc-toggle"
          data-testid="run-config-profiling-toggle"
          [attr.aria-pressed]="profile.profilingEnabled()"
          [disabled]="!canToggleProfiling()"
          (click)="onToggleProfiling()"
        >
          <span>Live Folded Profiling</span>
          <span class="mono pill" [class.is-on]="profile.profilingEnabled()">
            {{ profile.profilingEnabled() ? 'ON' : 'OFF' }}
          </span>
        </button>
      </div>

      <div class="rc-actions">
        <button type="button" class="rc-link" data-testid="run-config-open-elf" (click)="navigate('/open')">
          Open ELF / Workspace...
        </button>
        @if (targets.hasTargetsCap()) {
          <button type="button" class="rc-link" data-testid="run-config-targets" (click)="navigate('/targets')">
            Targets &amp; Flash...
          </button>
        }
        <button type="button" class="rc-link" data-testid="run-config-connection" (click)="onOpenConnection($event)">
          Connection &amp; Auth...
        </button>
      </div>
    </div>
  `,
  styles: [
    `
      .rc-popover {
        position: absolute;
        top: calc(100% + 6px);
        left: 0;
        z-index: 40;
        width: 280px;
        -webkit-app-region: no-drag;
        app-region: no-drag;
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-md);
        background: var(--es-surface);
        box-shadow: var(--es-shadow-popover, 0 12px 28px rgba(0, 0, 0, 0.35));
        padding: 10px;
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .rc-section { display: flex; flex-direction: column; gap: 6px; }
      .rc-item, .rc-toggle, .rc-link {
        -webkit-app-region: no-drag; app-region: no-drag;
        display: flex; align-items: center; justify-content: space-between; width: 100%;
        border: 1px solid transparent; border-radius: var(--es-radius-sm);
        background: transparent; color: var(--es-text-primary);
        padding: 5px 8px; font-size: 12px; cursor: pointer; text-align: left;
      }
      .rc-item:hover, .rc-toggle:hover:not(:disabled), .rc-link:hover { background: var(--es-interactive); }
      .rc-item.is-active { border-color: var(--es-signal-cursor); background: var(--es-interactive); }
      .rc-row { display: flex; justify-content: space-between; padding: 2px 8px; font-size: 12px; color: var(--es-text-secondary); }
      .pill { font-size: 10px; padding: 1px 6px; border-radius: var(--es-radius-full); background: var(--es-chrome-deep); color: var(--es-text-muted); }
      .pill.is-on { color: var(--es-signal-cursor); }
      .rc-toggle:disabled { opacity: 0.45; cursor: not-allowed; }
      .rc-actions { border-top: 1px solid var(--es-divider); padding-top: 8px; display: flex; flex-direction: column; gap: 2px; }
    `,
  ],
})
export class TopBarRunConfigComponent {
  protected readonly targets = inject(TargetsStore);
  protected readonly profile = inject(ProfileStore);
  protected readonly rewind = inject(RewindStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly router = inject(Router);

  public readonly closePopover = output<void>();
  public readonly openConnection = output<void>();

  protected readonly rewindCapable = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_RECOVERY)
  );
  protected readonly canToggleProfiling = computed(
    () => this.rpc.isConnected() && this.rpc.sessionLoaded() && !this.rpc.observeOnly()
  );

  protected keyOf = targetKeyFor;

  protected onToggleProfiling(): void {
    void this.profile.toggleFolded();
  }

  protected navigate(route: string): void {
    this.closePopover.emit();
    void this.router.navigateByUrl(route);
  }

  protected onOpenConnection(event?: Event): void {
    event?.stopPropagation();
    this.closePopover.emit();
    this.openConnection.emit();
  }
}
