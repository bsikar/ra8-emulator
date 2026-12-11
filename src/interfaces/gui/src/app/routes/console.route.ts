import { ChangeDetectionStrategy, Component, inject } from '@angular/core';
import { ConsoleStore } from '../core/stores/console.store';
import { type WatchTriggerAction } from '../features/console/console-model';
import { ConsoleSidebarComponent } from '../features/console/console-sidebar.component';
import { ConsoleStreamComponent } from '../features/console/console-stream.component';
import { SplitPaneComponent } from '../shared/ui/split-pane.component';

@Component({
  selector: 'app-console-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SplitPaneComponent, ConsoleStreamComponent, ConsoleSidebarComponent],
  template: `
    <div class="console-shell">
      <app-split-pane primarySize="72%" persistKey="console-split" [minPrimaryPx]="420" [minSecondaryPx]="240">
        <app-console-stream
          pane-primary
          [symbolDecoderEnabled]="consoleStore.symbolDecoderEnabled()"
          [markedEntryIds]="consoleStore.markedEntryIds()"
        />
        <app-console-sidebar
          pane-secondary
          [symbolDecoderEnabled]="consoleStore.symbolDecoderEnabled()"
          [watchRules]="consoleStore.watchRules()"
          (symbolDecoderChanged)="consoleStore.symbolDecoderEnabled.set($event)"
          (addRule)="onAddRule($event)"
          (removeRule)="onRemoveRule($event)"
        />
      </app-split-pane>
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .console-shell { height: 100%; min-height: 0; min-width: 0; background: var(--es-canvas); }
    `,
  ],
})
export class ConsoleRouteComponent {
  protected readonly consoleStore = inject(ConsoleStore);

  protected onAddRule(evt: { pattern: string; action: WatchTriggerAction; pauseOnMatch: boolean }): void {
    this.consoleStore.addWatchRule(evt);
  }

  protected onRemoveRule(id: string): void {
    this.consoleStore.removeWatchRule(id);
  }
}
