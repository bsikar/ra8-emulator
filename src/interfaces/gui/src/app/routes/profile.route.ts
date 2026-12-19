import { ChangeDetectionStrategy, Component, OnDestroy, effect, inject, signal } from '@angular/core';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { ExecutionStore } from '../core/stores/execution.store';
import { ProfileStore } from '../core/stores/profile.store';
import { ProfileCoveragePaneComponent } from '../features/profile/profile-coverage-pane.component';
import { ProfileFlamegraphPaneComponent } from '../features/profile/profile-flamegraph-pane.component';
import { ProfileMetricsSidebarComponent } from '../features/profile/profile-metrics-sidebar.component';
import { ProfileTimelineCanvasComponent } from '../features/profile/profile-timeline-canvas.component';
import { ProfileTopBarComponent } from '../features/profile/profile-top-bar.component';
import { ProfileViewService } from '../features/profile/profile-view.service';
import { SplitPaneComponent } from '../shared/ui/split-pane.component';

export type ProfileLowerTab = 'flamegraph' | 'coverage';

@Component({
  selector: 'app-profile-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [
    SplitPaneComponent,
    ProfileTopBarComponent,
    ProfileTimelineCanvasComponent,
    ProfileFlamegraphPaneComponent,
    ProfileCoveragePaneComponent,
    ProfileMetricsSidebarComponent,
  ],
  template: `
    <div class="profile-shell">
      <app-profile-top-bar />
      <div class="profile-body">
        <app-split-pane primarySize="70%" persistKey="profile-main" [minPrimaryPx]="420" [minSecondaryPx]="240">
          <app-split-pane pane-primary direction="vertical" primarySize="44%" persistKey="profile-charts-v" [minPrimaryPx]="160" [minSecondaryPx]="180">
            <app-profile-timeline-canvas pane-primary />
            <div pane-secondary class="lower-pane">
              <div class="lower-tabs" role="tablist" aria-label="Profiler analysis views">
                <button
                  type="button"
                  role="tab"
                  class="lower-tab"
                  [class.is-active]="lowerTab() === 'flamegraph'"
                  [attr.aria-selected]="lowerTab() === 'flamegraph'"
                  data-testid="profile-tab-flamegraph"
                  (click)="selectLowerTab('flamegraph')"
                >Flamegraph &amp; Hotspots</button>
                <button
                  type="button"
                  role="tab"
                  class="lower-tab"
                  [class.is-active]="lowerTab() === 'coverage'"
                  [attr.aria-selected]="lowerTab() === 'coverage'"
                  data-testid="profile-tab-coverage"
                  (click)="selectLowerTab('coverage')"
                >Coverage Explorer</button>
              </div>
              <div class="lower-content">
                @if (lowerTab() === 'coverage') {
                  <app-profile-coverage-pane />
                } @else {
                  <app-profile-flamegraph-pane />
                }
              </div>
            </div>
          </app-split-pane>
          <app-profile-metrics-sidebar pane-secondary />
        </app-split-pane>
      </div>
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .profile-shell { display: flex; flex-direction: column; height: 100%; min-height: 0; min-width: 0; background: var(--es-canvas); }
      .profile-body { flex: 1; min-height: 0; min-width: 0; }
      .lower-pane { display: flex; flex-direction: column; height: 100%; min-height: 0; min-width: 0; background: var(--es-canvas); }
      .lower-tabs { display: flex; align-items: center; gap: 4px; padding: 4px 12px 0; background: var(--es-chrome-deep); border-bottom: 1px solid var(--es-border); }
      .lower-tab { border: 0; border-bottom: 2px solid transparent; background: transparent; color: var(--es-text-muted); font-size: 12px; padding: 5px 10px; cursor: pointer; }
      .lower-tab:hover { color: var(--es-text-primary); }
      .lower-tab.is-active { color: var(--es-text-primary); border-bottom-color: var(--es-signal-cursor); }
      .lower-content { flex: 1; min-height: 0; min-width: 0; }
    `,
  ],
})
export class ProfileRouteComponent implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly execution = inject(ExecutionStore);
  private readonly profile = inject(ProfileStore);
  private readonly view = inject(ProfileViewService);

  protected readonly lowerTab = signal<ProfileLowerTab>('flamegraph');

  constructor() {
    effect(() => {
      if (this.rpc.isConnected() && this.rpc.sessionLoaded()) {
        this.profile.startMetricsPoll(1000);
        void this.profile.refreshMetrics();
        void this.profile.refreshStacks(this.execution.cpu1Attached());
        void this.view.captureActiveWindow();
      } else {
        this.profile.stopMetricsPoll();
      }
    });

    effect(() => {
      const tab = this.lowerTab();
      const core = this.view.activeCaptureCore();
      if (tab === 'coverage' && this.rpc.isConnected() && this.rpc.sessionLoaded()) {
        void this.profile.refreshCoverage(core, true);
      }
    });
  }

  protected selectLowerTab(tab: ProfileLowerTab): void {
    this.lowerTab.set(tab);
  }

  public ngOnDestroy(): void {
    this.profile.stopMetricsPoll();
  }
}
